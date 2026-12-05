use super::{
    runtime_value::RuntimeValue, security::DeviceVerification, session::ChatSession, types::*,
};
use crate::ffi::StreamSink;
use matrix_sdk::{
    Client, Room, RoomState,
    encryption::verification::{VerificationRequest, VerificationRequestState},
    ruma::{
        DeviceId, RoomId, UserId,
        events::{
            key::verification::{VerificationMethod, request::ToDeviceKeyVerificationRequestEvent},
            room::{
                member::MembershipState,
                message::{MessageType, OriginalSyncRoomMessageEvent},
            },
        },
    },
};
use std::{
    collections::BTreeMap,
    sync::{
        Arc, Weak,
        atomic::{AtomicBool, AtomicU64, Ordering},
    },
    time::{Duration, Instant},
};
use tokio::sync::{Mutex, Notify};

struct Pending {
    key: RequestKey,
    request: RuntimeValue<VerificationRequest>,
    offer: VerificationOffer,
    received: Instant,
    /// Sent in a direct-message room with its sender.
    direct: bool,
    /// Live while the user is accepting it, so a new request must not
    /// displace it. The accepting call owns the mark, so it ends with that
    /// call, also when the call is cancelled at an await.
    accepting: Weak<()>,
}

#[derive(Clone, Debug, PartialEq, Eq, PartialOrd, Ord)]
struct RequestKey {
    user: String,
    room: Option<String>,
    flow: String,
}
impl RequestKey {
    fn for_request(request: &VerificationRequest) -> Self {
        Self::new(
            request.other_user_id(),
            request.room_id(),
            request.flow_id(),
        )
    }
    fn new(user: &UserId, room: Option<&RoomId>, flow: &str) -> Self {
        Self {
            user: user.to_string(),
            room: room.map(ToString::to_string),
            flow: flow.to_owned(),
        }
    }
    fn matches_event(&self, sender: &UserId, room: Option<&RoomId>, flow: &str) -> bool {
        self.user == sender.as_str()
            && self.room.as_deref() == room.map(RoomId::as_str)
            && self.flow == flow
    }
}

static NEXT_OFFER: AtomicU64 = AtomicU64::new(1);
// Keep capacity for a request from another device of the signed-in user.
fn has_offer_capacity(total: usize, remote: usize, self_verification: bool) -> bool {
    total < 8 && (self_verification || remote < 7)
}

#[derive(Clone, Copy)]
struct Slot {
    remote: bool,
    direct: bool,
    accepting: bool,
    received: Instant,
}

/// The pending offer that a new request may take the place of when the inbox
/// is full. Anyone who shares a group room with the user can send requests
/// there, so seven such senders could otherwise keep every other request out.
/// A direct-message room needs the user to accept its sender's invitation
/// first: a request from one displaces the oldest offer from a group room
/// that the user is not accepting.
fn displaceable(slots: &[Slot], direct: bool) -> Option<usize> {
    if !direct {
        return None;
    }
    slots
        .iter()
        .enumerate()
        .filter(|(_, slot)| slot.remote && !slot.direct && !slot.accepting)
        .min_by_key(|(_, slot)| slot.received)
        .map(|(index, _)| index)
}

/// Whether a request that does not fit, or is displaced, is answered with a
/// cancellation. In a group room that is a room event, and anyone there can
/// send requests: answering each would post on the user's behalf, unattended,
/// and tell the sender this client is online. Those are dropped quietly and
/// expire; one from a direct-message room or to-device is still answered.
fn answers_refusal(in_room: bool, direct: bool) -> bool {
    !in_room || direct
}

/// The mark an accepting call holds so that its offer is not displaced.
/// Overlapping accepts of one offer share it, so the offer stays protected
/// until the last of them ends.
fn accepting_mark(accepting: &mut Weak<()>) -> Arc<()> {
    accepting.upgrade().unwrap_or_else(|| {
        let mark = Arc::new(());
        *accepting = Arc::downgrade(&mark);
        mark
    })
}

fn next_offer_id() -> Option<String> {
    NEXT_OFFER
        .try_update(Ordering::Relaxed, Ordering::Relaxed, |id| id.checked_add(1))
        .ok()
        .map(|id| format!("verification-{id}"))
}

fn offered_device(request: &VerificationRequest) -> Option<matrix_sdk::ruma::OwnedDeviceId> {
    if !active_incoming(
        request.we_started(),
        request.is_passive(),
        request.is_done(),
        request.is_cancelled(),
    ) {
        return None;
    }
    match request.state() {
        VerificationRequestState::Requested {
            their_methods,
            other_device_data,
        } if their_methods.contains(&VerificationMethod::SasV1)
            && other_device_data.user_id() == request.other_user_id() =>
        {
            Some(other_device_data.device_id().to_owned())
        }
        _ => None,
    }
}

fn active_incoming(started: bool, passive: bool, done: bool, cancelled: bool) -> bool {
    !started && !passive && !done && !cancelled
}

fn live_offer(age: Duration, eligible: bool) -> bool {
    age < Duration::from_secs(600) && eligible
}

fn addressed_to_us(own: Option<&UserId>, recipient: &UserId, sender: &UserId) -> bool {
    own == Some(recipient) && own != Some(sender)
}

fn scope_matches(
    own: Option<&UserId>,
    request_own: &UserId,
    other: &UserId,
    room: Option<&RoomId>,
    joined: bool,
) -> bool {
    own == Some(request_own)
        && if request_own == other {
            room.is_none()
        } else {
            room.is_some() && joined
        }
}

fn device_matches(offered: Option<&DeviceId>, event_device: &DeviceId) -> bool {
    offered == Some(event_device)
}

fn joined_scope(state: RoomState, membership: Option<&MembershipState>) -> bool {
    state == RoomState::Joined && membership == Some(&MembershipState::Join)
}

async fn valid_scope(client: &Client, request: &VerificationRequest) -> bool {
    if offered_device(request).is_none() {
        return false;
    }
    let joined = if let Some(room) = request.room_id().and_then(|id| client.get_room(id)) {
        joined_sender(&room, request.other_user_id()).await
    } else {
        false
    };
    scope_matches(
        client.user_id(),
        request.own_user_id(),
        request.other_user_id(),
        request.room_id(),
        joined,
    )
}

/// Whether `room` is a direct-message room with `sender`.
async fn direct_with(room: &Room, sender: &UserId) -> bool {
    room.is_direct().await.unwrap_or(false)
        && room
            .direct_targets()
            .iter()
            .any(|target| target.as_user_id() == Some(sender))
}

async fn joined_sender(room: &Room, sender: &UserId) -> bool {
    let member = room.get_member_no_sync(sender).await.ok().flatten();
    joined_scope(
        room.state(),
        member.as_ref().map(|member| member.membership()),
    )
}

// Acceptance advances the SDK request before its network send completes. The
// same request cannot safely be accepted again after an error or cancellation.
// End that attempt even if its FFI caller disappears before receiving a reply.
struct AcceptanceAttempt {
    request: Option<VerificationRequest>,
    runtime: tokio::runtime::Handle,
}
impl Drop for AcceptanceAttempt {
    fn drop(&mut self) {
        if let Some(request) = self.request.take() {
            self.runtime.spawn(async move {
                // SDK cancellation changes local state before sending. Delivery
                // is best effort while offline and must not hold up shutdown.
                let _ = tokio::time::timeout(Duration::from_secs(2), request.cancel()).await;
            });
        }
    }
}
#[derive(Default)]
pub(super) struct VerificationInbox {
    pending: Mutex<BTreeMap<String, Pending>>,
    changed: Notify,
}
impl VerificationInbox {
    pub(super) fn install(client: &Client) -> Arc<Self> {
        let inbox = Arc::new(Self::default());
        let weak = Arc::downgrade(&inbox);
        client.add_event_handler(
            move |event: ToDeviceKeyVerificationRequestEvent, client: Client| {
                let weak = weak.clone();
                async move {
                    let Some(inbox) = weak.upgrade() else { return };
                    if client.user_id() != Some(event.sender.as_ref()) {
                        return;
                    }
                    let Some(request) = client
                        .encryption()
                        .get_verification_request(&event.sender, &event.content.transaction_id)
                        .await
                    else {
                        return;
                    };
                    inbox
                        .insert(
                            &client,
                            request,
                            (&event.sender, None, event.content.transaction_id.as_str()),
                            &event.content.from_device,
                        )
                        .await;
                }
            },
        );
        let weak = Arc::downgrade(&inbox);
        client.add_event_handler(
            move |event: OriginalSyncRoomMessageEvent, room: Room, client: Client| {
                let weak = weak.clone();
                async move {
                    let Some(inbox) = weak.upgrade() else { return };
                    let MessageType::VerificationRequest(content) = &event.content.msgtype else {
                        return;
                    };
                    if !addressed_to_us(client.user_id(), &content.to, &event.sender)
                        || !joined_sender(&room, &event.sender).await
                    {
                        return;
                    }
                    let Some(request) = client
                        .encryption()
                        .get_verification_request(&event.sender, event.event_id.as_str())
                        .await
                    else {
                        return;
                    };
                    inbox
                        .insert(
                            &client,
                            request,
                            (&event.sender, Some(room.room_id()), event.event_id.as_str()),
                            &content.from_device,
                        )
                        .await;
                }
            },
        );
        inbox
    }
    async fn insert(
        &self,
        client: &Client,
        request: VerificationRequest,
        event_scope: (&UserId, Option<&RoomId>, &str),
        device: &DeviceId,
    ) {
        let (sender, room, flow) = event_scope;
        let key = RequestKey::for_request(&request);
        if !key.matches_event(sender, room, flow)
            || !device_matches(offered_device(&request).as_deref(), device)
            || !valid_scope(client, &request).await
        {
            return;
        }
        let mut pending = self.pending.lock().await;
        pending
            .retain(|_, p| live_offer(p.received.elapsed(), offered_device(&p.request).is_some()));
        if pending.values().any(|p| p.key == key) {
            return;
        }
        let Some(id) = next_offer_id() else { return };
        let direct = match request.room_id().and_then(|id| client.get_room(id)) {
            Some(room) => direct_with(&room, request.other_user_id()).await,
            None => false,
        };
        let remote = pending.values().filter(|p| p.key.room.is_some()).count();
        let mut displaced = None;
        if !has_offer_capacity(pending.len(), remote, request.is_self_verification()) {
            let slots: Vec<Slot> = pending
                .values()
                .map(|p| Slot {
                    remote: p.key.room.is_some(),
                    direct: p.direct,
                    accepting: p.accepting.strong_count() > 0,
                    received: p.received,
                })
                .collect();
            let Some(index) = displaceable(&slots, direct) else {
                drop(pending);
                if answers_refusal(room.is_some(), direct) {
                    let _ = tokio::time::timeout(Duration::from_secs(2), request.cancel()).await;
                }
                return;
            };
            let displaced_id = pending.keys().nth(index).cloned();
            displaced = displaced_id.and_then(|id| pending.remove(&id));
        }
        let offer = VerificationOffer {
            id: id.clone(),
            user_id: request.other_user_id().to_string(),
            device_id: device.to_string(),
        };
        pending.insert(
            id,
            Pending {
                key,
                request: RuntimeValue::new(request),
                offer,
                received: Instant::now(),
                direct,
                accepting: Weak::new(),
            },
        );
        drop(pending);
        self.changed.notify_waiters();
        // Only an offer from a group room is displaced, so none is answered.
        if let Some(displaced) = displaced
            && answers_refusal(displaced.key.room.is_some(), displaced.direct)
        {
            let _ = tokio::time::timeout(Duration::from_secs(2), displaced.request.cancel()).await;
        }
    }
    pub(super) async fn offers(&self) -> Vec<VerificationOffer> {
        let mut pending = self.pending.lock().await;
        pending
            .retain(|_, p| live_offer(p.received.elapsed(), offered_device(&p.request).is_some()));
        pending.values().map(|p| p.offer.clone()).collect()
    }
}
fn unavailable() -> CoreError {
    CoreError::new(
        CoreErrorKind::InvalidInput,
        "This verification request has expired or was handled on another device.",
        false,
    )
}
impl ChatSession {
    pub async fn watch_verification_offers(
        &self,
        sink: StreamSink<Vec<VerificationOffer>>,
    ) -> Result<(), CoreError> {
        let mut previous = None;
        loop {
            let changed = self.verification_inbox.changed.notified();
            let offers = self.verification_inbox.offers().await;
            let idle = offers.is_empty();
            if previous.as_ref() != Some(&offers) {
                if sink.add(offers.clone()).await.is_err() {
                    return Ok(());
                }
                previous = Some(offers);
            }
            tokio::select! {
                _ = self.stop.cancelled() => return Ok(()),
                _ = changed => {},
                _ = tokio::time::sleep(Duration::from_secs(1)), if !idle => {},
            }
        }
    }
    pub async fn accept_verification_offer(
        &self,
        id: String,
    ) -> Result<DeviceVerification, CoreError> {
        self.ensure_open()?;
        let _ = self.verification_inbox.offers().await;
        // Marked under the lock, so a request arriving during the checks
        // below cannot displace and cancel the offer being accepted. The mark
        // ends when this call returns or is cancelled.
        let (request, _accepting) = {
            let mut pending = self.verification_inbox.pending.lock().await;
            let pending = pending.get_mut(&id).ok_or_else(unavailable)?;
            (
                pending.request.clone(),
                accepting_mark(&mut pending.accepting),
            )
        };
        if !request.is_self_verification() {
            self.ensure_user_verification_ready().await?;
        }
        if !valid_scope(&self.client, &request).await {
            self.verification_inbox.pending.lock().await.remove(&id);
            self.verification_inbox.changed.notify_waiters();
            return Err(unavailable());
        }
        let pending = self
            .verification_inbox
            .pending
            .lock()
            .await
            .remove(&id)
            .ok_or_else(unavailable)?;
        self.verification_inbox.changed.notify_waiters();
        if !live_offer(
            pending.received.elapsed(),
            offered_device(&pending.request).is_some(),
        ) {
            return Err(unavailable());
        }
        let mut attempt = AcceptanceAttempt {
            request: Some(pending.request.clone()),
            runtime: tokio::runtime::Handle::current(),
        };
        pending
            .request
            .accept_with_methods(vec![VerificationMethod::SasV1])
            .await
            .map_err(|_| {
                CoreError::new(
                    CoreErrorKind::Network,
                    "Could not accept verification. This attempt has ended. Reconnect and start a new verification on the other device.",
                    false,
                )
            })?;
        attempt.request.take();
        Ok(DeviceVerification {
            client: RuntimeValue::new(self.client.clone()),
            request: pending.request,
            sas: Mutex::new(None),
            confirmed: AtomicBool::new(false),
            stop: self.stop.child_token(),
        })
    }
    pub async fn reject_verification_offer(&self, id: String) -> Result<(), CoreError> {
        self.ensure_open()?;
        let pending = self.verification_inbox.pending.lock().await.remove(&id);
        self.verification_inbox.changed.notify_waiters();
        if let Some(pending) = pending {
            pending.request.cancel().await.map_err(|_| unavailable())?;
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    #[test]
    fn own_device_keeps_a_slot_without_evicting_an_existing_offer() {
        assert!(super::has_offer_capacity(6, 6, false));
        assert!(!super::has_offer_capacity(7, 7, false));
        assert!(super::has_offer_capacity(7, 7, true));
        assert!(super::has_offer_capacity(7, 6, false));
        assert!(!super::has_offer_capacity(8, 7, true));
    }

    #[test]
    fn refusals_post_nothing_in_group_rooms() {
        use super::answers_refusal;
        // Group room: no automatic room event.
        assert!(!answers_refusal(true, false));
        // A direct-message room the user accepted, or to-device.
        assert!(answers_refusal(true, true));
        assert!(answers_refusal(false, false));
    }

    #[test]
    fn a_direct_message_request_displaces_only_the_oldest_group_room_offer() {
        use super::{Slot, displaceable};
        use std::time::{Duration, Instant};
        let start = Instant::now();
        let at = |seconds| start + Duration::from_secs(seconds);
        let group = |seconds| Slot {
            remote: true,
            direct: false,
            accepting: false,
            received: at(seconds),
        };
        let direct = |seconds| Slot {
            remote: true,
            direct: true,
            accepting: false,
            received: at(seconds),
        };
        let own = Slot {
            remote: false,
            direct: false,
            accepting: false,
            received: start,
        };
        // Seven senders in a shared group room fill the remote places.
        let flooded: Vec<Slot> = [own]
            .into_iter()
            .chain([5, 3, 9, 4, 8, 6, 7].map(group))
            .collect();
        // Another group-room request is still declined, and nothing is evicted.
        assert_eq!(displaceable(&flooded, false), None);
        // A request from a direct-message room takes the oldest group offer.
        assert_eq!(displaceable(&flooded, true), Some(2));
        // Offers from direct-message rooms and the own device are never displaced.
        let direct_only: Vec<Slot> = [own].into_iter().chain((1..=7).map(direct)).collect();
        assert_eq!(displaceable(&direct_only, true), None);
        let mixed = vec![own, direct(1), group(9), direct(2), group(3)];
        assert_eq!(displaceable(&mixed, true), Some(4));
        // An offer the user is accepting stays; the next oldest goes instead.
        let accepting = |slot: Slot| Slot {
            accepting: true,
            ..slot
        };
        let mut flooded = flooded;
        flooded[2] = accepting(flooded[2]);
        assert_eq!(displaceable(&flooded, true), Some(4));
        let all_accepting: Vec<Slot> = [own]
            .into_iter()
            .chain((1..=7).map(|seconds| accepting(group(seconds))))
            .collect();
        assert_eq!(displaceable(&all_accepting, true), None);
    }

    use super::*;
    use matrix_sdk::ruma::{device_id, room_id, user_id};
    use std::collections::BTreeSet;

    #[test]
    fn an_overlapping_accept_that_fails_early_keeps_the_offer_protected() {
        let mut accepting = Weak::new();
        let first = accepting_mark(&mut accepting);
        // A second accept of the same offer starts, then fails at once.
        drop(accepting_mark(&mut accepting));
        assert!(
            accepting.strong_count() > 0,
            "the first accept still protects the offer"
        );
        drop(first);
        assert_eq!(accepting.strong_count(), 0);
    }

    #[test]
    fn a_cancelled_acceptance_no_longer_keeps_its_offer_from_being_displaced() {
        use futures_util::FutureExt;
        let start = Instant::now();
        let slots = |accepting: &Weak<()>| {
            [
                Slot {
                    remote: false,
                    direct: false,
                    accepting: false,
                    received: start,
                },
                Slot {
                    remote: true,
                    direct: false,
                    accepting: accepting.strong_count() > 0,
                    received: start,
                },
            ]
        };
        // As in accept_verification_offer, the call owns the mark across its
        // awaits, and the FFI can drop that call at any of them.
        let mark = Arc::new(());
        let accepting = Arc::downgrade(&mark);
        let mut call = Box::pin(async move {
            let _accepting = mark;
            std::future::pending::<()>().await
        });
        assert!((&mut call).now_or_never().is_none());
        assert_eq!(displaceable(&slots(&accepting), true), None);
        drop(call);
        assert_eq!(displaceable(&slots(&accepting), true), Some(1));
    }

    #[test]
    fn untrusted_transaction_ids_cannot_alias_another_sender_or_room() {
        let alice = user_id!("@alice:example.org");
        let bob = user_id!("@bob:example.org");
        let room = room_id!("!one:example.org");
        let other_room = room_id!("!two:example.org");
        let keys = [
            RequestKey::new(alice, None, "chosen-flow"),
            RequestKey::new(bob, None, "chosen-flow"),
            RequestKey::new(alice, Some(room), "chosen-flow"),
            RequestKey::new(alice, Some(other_room), "chosen-flow"),
        ];
        assert_eq!(keys.iter().collect::<BTreeSet<_>>().len(), 4);
        let key = &keys[2];
        assert!(key.matches_event(alice, Some(room), "chosen-flow"));
        assert!(!key.matches_event(bob, Some(room), "chosen-flow"));
        assert!(!key.matches_event(alice, Some(other_room), "chosen-flow"));
        assert!(!key.matches_event(alice, None, "chosen-flow"));
        assert!(!key.matches_event(alice, Some(room), "other-flow"));
        let ids: BTreeSet<_> = (0..100).map(|_| next_offer_id().unwrap()).collect();
        assert_eq!(ids.len(), 100);
        assert!(!ids.contains("chosen-flow"));
    }

    #[test]
    fn only_current_addressed_member_requests_with_the_sdk_device_are_eligible() {
        let own = user_id!("@alice:example.org");
        let peer = user_id!("@bob:example.org");
        let foreign = user_id!("@eve:example.org");
        let room = Some(room_id!("!one:example.org"));
        assert!(addressed_to_us(Some(own), own, peer));
        assert!(!addressed_to_us(Some(own), foreign, peer));
        assert!(!addressed_to_us(Some(own), own, own));
        assert!(!addressed_to_us(None, own, peer));
        assert!(scope_matches(Some(own), own, peer, room, true));
        assert!(!scope_matches(Some(own), foreign, peer, room, true));
        assert!(!scope_matches(Some(own), own, peer, None, true));
        assert!(!scope_matches(Some(own), own, peer, room, false));
        assert!(scope_matches(Some(own), own, own, None, false));
        assert!(!scope_matches(Some(own), own, own, room, true));
        assert!(device_matches(
            Some(device_id!("SDK_DEVICE")),
            device_id!("SDK_DEVICE")
        ));
        assert!(!device_matches(
            Some(device_id!("SDK_DEVICE")),
            device_id!("FORGED_DEVICE")
        ));
        assert!(!device_matches(None, device_id!("SDK_DEVICE")));
        assert!(joined_scope(
            RoomState::Joined,
            Some(&MembershipState::Join)
        ));
        for state in [RoomState::Invited, RoomState::Left, RoomState::Knocked] {
            assert!(!joined_scope(state, Some(&MembershipState::Join)));
        }
        for membership in [
            None,
            Some(MembershipState::Invite),
            Some(MembershipState::Leave),
            Some(MembershipState::Ban),
        ] {
            assert!(!joined_scope(RoomState::Joined, membership.as_ref()));
        }
        assert!(active_incoming(false, false, false, false));
        for flags in [
            (true, false, false, false),
            (false, true, false, false),
            (false, false, true, false),
            (false, false, false, true),
        ] {
            assert!(!active_incoming(flags.0, flags.1, flags.2, flags.3));
        }
        assert!(live_offer(Duration::from_secs(599), true));
        assert!(!live_offer(Duration::from_secs(600), true));
        assert!(!live_offer(Duration::ZERO, false));
    }
}
