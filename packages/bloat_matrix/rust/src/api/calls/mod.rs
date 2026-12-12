//! Native MatrixRTC room calls: membership, media keys and the LiveKit grant.
//! The media itself (LiveKit and WebRTC) attaches to a joined [`RtcCall`].
//! See docs/calls-plan.md.

#[cfg(any(target_os = "macos", target_os = "ios"))]
mod camera;
pub(crate) mod keys;
#[cfg(any(target_os = "macos", target_os = "ios"))]
pub mod media;
pub(crate) mod membership;
mod room;
#[cfg(any(target_os = "macos", target_os = "ios"))]
mod session;
#[cfg(not(any(target_os = "macos", target_os = "ios")))]
#[path = "unavailable.rs"]
mod session;
pub mod state;
pub(crate) mod transport;
#[cfg(any(target_os = "macos", target_os = "ios"))]
pub mod video;

#[cfg(test)]
mod fixture_tests;
#[cfg(target_os = "macos")]
mod screen;
#[cfg(target_os = "ios")]
#[path = "screen_unavailable.rs"]
mod screen;

use std::{
    collections::HashMap,
    sync::Arc,
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};

use matrix_sdk::{
    Client, Room,
    deserialized_responses::EncryptionInfo,
    event_handler::EventHandlerDropGuard,
    ruma::{
        OwnedDeviceId, OwnedUserId,
        api::client::delayed_events::update_delayed_event::UpdateAction,
        events::{AnySyncStateEvent, AnyToDeviceEvent, AnyToDeviceEventContent},
        serde::Raw,
    },
};
use matrix_sdk_crypto::CollectStrategy;
use serde_json::Value;
use tokio::sync::{Mutex, Notify, mpsc};
use tokio_util::sync::CancellationToken;

pub use keys::MediaKey;
pub use membership::CallIntent;
pub use room::CallRegistry;
#[cfg(not(any(target_os = "macos", target_os = "ios")))]
pub use session::VideoSink;
pub use session::{CallAudio, CallSession, CallVideo};
pub use state::{CallMemberState, CallPhase, CallState, ScreenShare, VideoSize, VideoSource};
#[cfg(any(target_os = "macos", target_os = "ios"))]
pub use video::VideoSink;

use self::{
    keys::{KeyPlan, OutboundKey, Participant},
    membership::Member,
    transport::SfuGrant,
};
use crate::api::types::{CoreError, CoreErrorKind};

/// Membership changes are also checked this often, so expiry is noticed.
const MEMBER_POLL: Duration = Duration::from_secs(5);
/// Keys whose sender has no membership yet are kept this long.
const PENDING_KEY_LIFETIME: Duration = Duration::from_secs(60);
/// A sent membership that has not reached this device's room state by then
/// is taken as lost.
const MEMBERSHIP_ARRIVAL: Duration = Duration::from_secs(30);
/// At most this many such keys are kept, the newest per device first.
const PENDING_KEYS: usize = 256;
const PENDING_KEYS_PER_DEVICE: usize = 4;
/// A device the key could not be sent to (for example one its owner has not
/// cross-signed) is tried again after this long, doubling up to the limit.
const RETRY_FIRST: Duration = Duration::from_secs(5);
const RETRY_LIMIT: Duration = Duration::from_secs(5 * 60);

fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |elapsed| elapsed.as_millis() as u64)
}

/// Something the media layer and the interface follow.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum CallUpdate {
    /// The other participants now in the call, oldest first.
    Participants(Vec<CallParticipant>),
    /// A key another participant encrypts its media with.
    RemoteKey { identity: String, key: MediaKey },
    /// This device should encrypt its media with this key from now on.
    OwnKey(MediaKey),
    /// This device can no longer be in the call, for this reason.
    Ended(String),
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct CallParticipant {
    pub user_id: String,
    pub device_id: String,
    /// The LiveKit participant identity.
    pub identity: String,
    pub bloat: bool,
    pub intent: Option<String>,
}

impl From<&Member> for CallParticipant {
    fn from(member: &Member) -> Self {
        Self {
            user_id: member.participant.user_id.clone(),
            device_id: member.participant.device_id.clone(),
            identity: member.participant.identity(),
            bloat: member.bloat,
            intent: member.intent.clone(),
        }
    }
}

struct Received {
    sender: OwnedUserId,
    key: keys::ReceivedKey,
    at: Instant,
}

/// This device's membership in one room's call.
pub struct RtcCall {
    client: Client,
    room: Room,
    own: Participant,
    state_key: String,
    grant: SfuGrant,
    stop: CancellationToken,
    delay_id: Arc<Mutex<Option<String>>>,
    handlers: Vec<EventHandlerDropGuard>,
    tasks: Vec<tokio::task::JoinHandle<()>>,
}

impl RtcCall {
    /// Joins `room`'s call: schedules the leave where the server supports it,
    /// sends this device's membership, starts sharing keys and gets the
    /// LiveKit grant. Updates arrive on the returned receiver.
    ///
    /// Run it to completion (`CallSession` runs it in its own task): a join
    /// dropped after sending the membership leaves it to the scheduled leave
    /// or its expiry.
    pub async fn join(
        client: Client,
        room: Room,
        intent: CallIntent,
    ) -> Result<(Self, mpsc::UnboundedReceiver<CallUpdate>), CoreError> {
        let user_id = client.user_id().map(ToOwned::to_owned);
        let device_id = client.device_id().map(ToOwned::to_owned);
        let (Some(user_id), Some(device_id)) = (user_id, device_id) else {
            return Err(CoreError::new(
                CoreErrorKind::SessionExpired,
                "Sign in again to join calls.",
                false,
            ));
        };
        // Media keys go to the participants' devices, which the client only
        // follows for members of encrypted rooms, and Bloat's media is always
        // end-to-end encrypted.
        let encryption = room.latest_encryption_state().await.map_err(|_| {
            CoreError::new(
                CoreErrorKind::Network,
                "Could not check this room's encryption.",
                true,
            )
        })?;
        if !encryption.is_encrypted() {
            return Err(CoreError::new(
                CoreErrorKind::InvalidInput,
                "Calls are only available in encrypted rooms for now.",
                false,
            ));
        }
        let room_id = room.room_id().to_owned();
        let service = transport::livekit_service(&client).await?;
        let own = Participant {
            user_id: user_id.to_string(),
            device_id: device_id.to_string(),
            created_ts: now_ms(),
        };
        let version = room.clone_info().room_version().cloned();
        let state_key = membership::state_key(&own.user_id, &own.device_id, version.as_ref());
        let content = membership::join_content(
            &own,
            room_id.as_str(),
            &service.advertised,
            intent,
            Some(own.created_ts),
            membership::EXPIRES,
        );

        // Listen before joining: others send keys as soon as they see us.
        let stop = CancellationToken::new();
        let (updates, receiver) = mpsc::unbounded_channel();
        let changed = Arc::new(Notify::new());
        let (keys_in, keys_out) = mpsc::unbounded_channel();
        let handlers = vec![
            client.event_handler_drop_guard(client.add_room_event_handler(&room_id, {
                let changed = changed.clone();
                move |event: Raw<AnySyncStateEvent>| {
                    let changed = changed.clone();
                    async move {
                        if event.get_field::<String>("type").ok().flatten().as_deref()
                            == Some(membership::MEMBER_EVENT_TYPE)
                        {
                            changed.notify_one();
                        }
                    }
                }
            })),
            client.event_handler_drop_guard(client.add_event_handler({
                let room_id = room_id.to_string();
                move |event: Raw<AnyToDeviceEvent>, info: Option<EncryptionInfo>| {
                    let keys_in = keys_in.clone();
                    let room_id = room_id.clone();
                    async move {
                        if let Some(received) = verified_key(&event, info.as_ref(), &room_id) {
                            let _ = keys_in.send(received);
                        }
                    }
                }
            })),
        ];

        let delayed = membership::supports_delayed_events(&client).await;
        let delay_id = if delayed {
            match membership::schedule_leave(&client, &room_id, &state_key).await {
                Ok(id) => Some(id),
                Err(error)
                    if matches!(
                        error.client_api_error_kind(),
                        Some(matrix_sdk::ruma::api::error::ErrorKind::Forbidden)
                    ) =>
                {
                    return Err(forbidden());
                }
                // Join without one; the membership keeper schedules it.
                Err(_) => None,
            }
        } else {
            None
        };
        if let Err(error) = membership::send_membership(&room, &state_key, &content).await {
            if let Some(id) = &delay_id {
                let _ = membership::update_leave(&client, id, UpdateAction::Cancel).await;
            }
            return Err(join_error(&error));
        }
        let delay_id = Arc::new(Mutex::new(delay_id));

        let grant = match transport::request_grant(&client, &service.url, room_id.as_str()).await {
            Ok(grant) => grant,
            Err(error) => {
                leave_membership(&client, &room, &state_key, &delay_id).await;
                return Err(error);
            }
        };

        let keeper = Keeper {
            client: client.clone(),
            room: room.clone(),
            own: own.clone(),
            state_key: state_key.clone(),
            service: service.advertised,
            intent,
            delay_id: delay_id.clone(),
        };
        let mut tasks = Vec::new();
        // On its own timer: a slow membership send must not let the
        // scheduled leave fire.
        if delayed {
            tasks.push(tokio::spawn(keep_leave_scheduled(
                keeper.clone(),
                stop.clone(),
            )));
        }
        tasks.push(tokio::spawn(keep_membership(
            keeper,
            updates.clone(),
            stop.clone(),
        )));
        tasks.push(tokio::spawn(share_keys(
            client.clone(),
            room.clone(),
            own.clone(),
            updates,
            changed,
            keys_out,
            stop.clone(),
        )));

        Ok((
            Self {
                client,
                room,
                own,
                state_key,
                grant,
                stop,
                delay_id,
                handlers,
                tasks,
            },
            receiver,
        ))
    }

    /// Where to connect for media, and the token to connect with.
    pub fn sfu(&self) -> (&str, &str) {
        (&self.grant.url, &self.grant.jwt)
    }

    /// This device's LiveKit participant identity.
    pub fn identity(&self) -> String {
        self.own.identity()
    }

    /// Ends this device's membership and stops sharing keys.
    pub async fn leave(mut self) {
        self.stop.cancel();
        self.handlers.clear();
        for task in self.tasks.drain(..) {
            let _ = task.await;
        }
        leave_membership(&self.client, &self.room, &self.state_key, &self.delay_id).await;
    }
}

impl Drop for RtcCall {
    fn drop(&mut self) {
        // Without `leave`, the scheduled leave (or the membership's expiry)
        // ends the membership. The handlers go with their guards.
        self.stop.cancel();
    }
}

/// A refused membership usually means the room's power levels keep this
/// user out of calls; other failures may pass.
fn join_error(error: &matrix_sdk::Error) -> CoreError {
    match error
        .as_client_api_error()
        .and_then(|error| error.error_kind())
    {
        Some(matrix_sdk::ruma::api::error::ErrorKind::Forbidden) => forbidden(),
        _ => CoreError::new(
            CoreErrorKind::Network,
            "Could not join the call.",
            matches!(error, matrix_sdk::Error::Http(error) if super::errors::http_is_retryable(error)),
        ),
    }
}

fn forbidden() -> CoreError {
    CoreError::new(
        CoreErrorKind::InvalidInput,
        "This room does not let you join calls.",
        false,
    )
}

/// Sends the scheduled leave now, or empty membership content.
async fn leave_membership(
    client: &Client,
    room: &Room,
    state_key: &str,
    delay_id: &Mutex<Option<String>>,
) {
    if let Some(delay_id) = delay_id.lock().await.take()
        && membership::update_leave(client, &delay_id, UpdateAction::Send)
            .await
            .is_ok()
    {
        return;
    }
    let _ = membership::send_leave(room, state_key).await;
}

/// What the membership keeper needs to send this device's membership again.
#[derive(Clone)]
struct Keeper {
    client: Client,
    room: Room,
    own: Participant,
    state_key: String,
    service: String,
    intent: CallIntent,
    delay_id: Arc<Mutex<Option<String>>>,
}

impl Keeper {
    async fn send(&self, created_ts: u64, expires: Duration) -> matrix_sdk::Result<()> {
        let content = membership::join_content(
            &self.own,
            self.room.room_id().as_str(),
            &self.service,
            self.intent,
            Some(created_ts),
            expires,
        );
        membership::send_membership(&self.room, &self.state_key, &content).await
    }

    /// Restarts the scheduled leave, or schedules a new one where the server
    /// no longer has it (or never accepted one).
    async fn restart_leave(&self) {
        let mut current = self.delay_id.lock().await;
        let restarted = match current.as_deref() {
            Some(id) => membership::update_leave(&self.client, id, UpdateAction::Restart).await,
            None => Ok(()),
        };
        if (current.is_none() || restarted.as_ref().is_err_and(membership::leave_is_gone))
            && let Ok(id) = membership::schedule_leave(
                &self.client,
                &self.room.room_id().to_owned(),
                &self.state_key,
            )
            .await
        {
            *current = Some(id);
        }
    }

    /// Whether room state holds this device's membership.
    async fn present(&self) -> Option<bool> {
        let members = membership::members(&self.room, now_ms()).await.ok()?;
        Some(members.iter().any(|member| {
            member.participant.user_id == self.own.user_id
                && member.participant.device_id == self.own.device_id
        }))
    }
}

/// Restarts the scheduled leave until the call ends; schedules a new one if
/// the server no longer has it. The server may have cancelled the leave when
/// the membership was sent, so the first restart is immediate.
async fn keep_leave_scheduled(keeper: Keeper, stop: CancellationToken) {
    loop {
        keeper.restart_leave().await;
        tokio::select! {
            _ = stop.cancelled() => return,
            _ = tokio::time::sleep(membership::LEAVE_RESTART) => {}
        }
    }
}

/// Keeps this device in the call until it is left, as matrix-js-sdk's
/// `MembershipManager` does: extends the membership by another `EXPIRES`
/// before it runs out (keeping `created_ts`), and joins again if the
/// membership has gone, for example because the server sent the scheduled
/// leave while this device slept. Ends the call when this device can no
/// longer be in it: it left the room, or the room refuses its membership.
async fn keep_membership(
    keeper: Keeper,
    updates: mpsc::UnboundedSender<CallUpdate>,
    stop: CancellationToken,
) {
    let mut created_ts = keeper.own.created_ts;
    let mut periods: u32 = 1;
    // A membership counts as gone once this device has seen it, or when it
    // still has not arrived well after it was sent, so a sync that has not
    // caught up with the join does not cause another.
    let mut seen = false;
    let mut sent = Instant::now();
    let end = |reason: &str| {
        let _ = updates.send(CallUpdate::Ended(reason.to_owned()));
    };
    loop {
        tokio::select! {
            _ = stop.cancelled() => return,
            _ = tokio::time::sleep(membership::LEAVE_RESTART) => {}
        }
        if keeper.room.state() != matrix_sdk::RoomState::Joined {
            return end("You are no longer in this room.");
        }
        let present = keeper.present().await;
        seen |= present == Some(true);
        let lost = sent.elapsed() > MEMBERSHIP_ARRIVAL;
        let result = match next_step(present, seen, lost, now_ms(), created_ts, periods) {
            Step::Wait => None,
            Step::Rejoin => {
                // Others saw this device leave: join afresh, with a scheduled
                // leave in place first so the new membership cannot outlive
                // this device.
                keeper.restart_leave().await;
                let now = now_ms();
                let result = keeper.send(now, membership::EXPIRES).await;
                if result.is_ok() {
                    created_ts = now;
                    periods = 1;
                    seen = false;
                    sent = Instant::now();
                }
                Some(result)
            }
            Step::Extend => {
                let result = keeper
                    .send(created_ts, membership::EXPIRES * (periods + 1))
                    .await;
                if result.is_ok() {
                    periods += 1;
                }
                Some(result)
            }
        };
        if let Some(Err(error)) = result
            && matches!(
                error
                    .as_client_api_error()
                    .and_then(|error| error.error_kind()),
                Some(matrix_sdk::ruma::api::error::ErrorKind::Forbidden)
            )
        {
            return end("This room no longer lets you join calls.");
        }
    }
}

#[derive(Debug, PartialEq, Eq)]
enum Step {
    Wait,
    /// The membership has gone: send a new one.
    Rejoin,
    /// The membership is about to expire: extend it by another `EXPIRES`.
    Extend,
}

/// What the membership keeper does next. `present` is whether this device's
/// membership is in the room state (none when that could not be read),
/// `seen` whether it has been there since it was sent, and `lost` whether it
/// is overdue.
fn next_step(
    present: Option<bool>,
    seen: bool,
    lost: bool,
    now: u64,
    created_ts: u64,
    periods: u32,
) -> Step {
    match present {
        Some(false) if seen || lost => Step::Rejoin,
        // Not arrived yet: it was only just sent.
        Some(false) => Step::Wait,
        _ if now >= renew_at(created_ts, periods) => Step::Extend,
        _ => Step::Wait,
    }
}

/// When a membership that lasts `periods` times `EXPIRES` from `created_ts`
/// is extended: the headroom before it would expire.
fn renew_at(created_ts: u64, periods: u32) -> u64 {
    created_ts
        .saturating_add((membership::EXPIRES * periods).as_millis() as u64)
        .saturating_sub(membership::EXPIRY_HEADROOM.as_millis() as u64)
}

/// A key from a to-device event, if it was Olm-encrypted by the device it
/// claims to come from.
fn verified_key(
    event: &Raw<AnyToDeviceEvent>,
    info: Option<&EncryptionInfo>,
    room_id: &str,
) -> Option<Received> {
    let info = info?;
    let event: Value = event.deserialize_as().ok()?;
    if event.get("type")?.as_str()? != keys::KEYS_EVENT_TYPE {
        return None;
    }
    let key = keys::parse_key_content(event.get("content")?, room_id)?;
    if event.get("sender")?.as_str()? != info.sender.as_str()
        || info.sender_device.as_deref().map(|device| device.as_str())
            != Some(key.device_id.as_str())
    {
        return None;
    }
    Some(Received {
        sender: info.sender.clone(),
        key,
        at: Instant::now(),
    })
}

/// Follows the call's participants: reports them, shares and rotates this
/// device's key, and passes on the keys others send once their membership
/// is known.
async fn share_keys(
    client: Client,
    room: Room,
    own: Participant,
    updates: mpsc::UnboundedSender<CallUpdate>,
    changed: Arc<Notify>,
    mut keys_in: mpsc::UnboundedReceiver<Received>,
    stop: CancellationToken,
) {
    let mut outbound = match MediaKey::random(keys::next_index(None)) {
        Ok(key) => OutboundKey::new(key),
        Err(_) => return,
    };
    let _ = updates.send(CallUpdate::OwnKey(outbound.key.clone()));
    let mut pending: Vec<Received> = Vec::new();
    let mut reported: Option<Vec<CallParticipant>> = None;
    // When the key was last rotated, until this device switches to it.
    let mut rotated: Option<Instant> = None;
    // The rotated key this device switches to, and when.
    let mut switch: Option<(tokio::time::Instant, MediaKey)> = None;
    let mut retries: HashMap<String, (Instant, Duration)> = HashMap::new();
    // Keys passed on per identity, so a repeated key is not reported again.
    let mut delivered: HashMap<String, Vec<MediaKey>> = HashMap::new();
    let mut deliver = |received: &Received, members: &[Member]| -> bool {
        let Some(member) = members.iter().find(|member| {
            member.participant.user_id == received.sender.as_str()
                && member.participant.device_id == received.key.device_id
        }) else {
            return false;
        };
        let identity = member.participant.identity();
        let seen = delivered.entry(identity.clone()).or_default();
        if !seen.contains(&received.key.key) {
            seen.push(received.key.key.clone());
            let _ = updates.send(CallUpdate::RemoteKey {
                identity,
                key: received.key.key.clone(),
            });
        }
        true
    };

    loop {
        if let Some((_, key)) = switch.take_if(|(at, _)| *at <= tokio::time::Instant::now()) {
            let _ = updates.send(CallUpdate::OwnKey(key));
        }
        let Ok(current) = membership::members(&room, now_ms()).await else {
            if wait(&stop, &changed, &mut keys_in, &mut pending, &switch).await {
                return;
            }
            continue;
        };
        let members = current;
        let others: Vec<Member> = members
            .iter()
            .filter(|member| {
                !(member.participant.user_id == own.user_id
                    && member.participant.device_id == own.device_id)
            })
            .cloned()
            .collect();
        let participants: Vec<CallParticipant> = others.iter().map(CallParticipant::from).collect();
        if reported.as_ref() != Some(&participants) {
            let _ = updates.send(CallUpdate::Participants(participants.clone()));
            reported = Some(participants);
        }

        let other_participants: Vec<Participant> = others
            .iter()
            .map(|member| member.participant.clone())
            .collect();
        match keys::plan(&outbound, &other_participants, Instant::now()) {
            KeyPlan::Keep => {}
            KeyPlan::Share(joined) => outbound.audience.extend(joined),
            KeyPlan::Rotate(everyone) => {
                if let Ok(key) = MediaKey::random(keys::next_index(Some(outbound.key.index))) {
                    outbound = OutboundKey::new(key);
                    outbound.audience.extend(everyone);
                    rotated = Some(Instant::now());
                    retries.clear();
                }
            }
        }

        // New audience members, and earlier failures (a device whose keys
        // were not known yet), get the current key.
        let now = Instant::now();
        let undelivered: Vec<Participant> = outbound
            .undelivered(&other_participants)
            .into_iter()
            .filter(|participant| {
                retries
                    .get(&participant.identity())
                    .is_none_or(|(at, _)| *at <= now)
            })
            .collect();
        if !undelivered.is_empty() {
            let delivery = send_key(&client, &room, &own, &outbound.key, &undelivered).await;
            // Only devices the sharing policy refuses wait longer each time;
            // a network error or unknown device keys are retried next round.
            for participant in &delivery.refused {
                let identity = participant.identity();
                let wait = retries
                    .get(&identity)
                    .map_or(RETRY_FIRST, |(_, wait)| (*wait * 2).min(RETRY_LIMIT));
                retries.insert(identity, (Instant::now() + wait, wait));
            }
            for participant in &delivery.sent {
                retries.remove(&participant.identity());
            }
            outbound.delivered.extend(delivery.sent);
        }
        // Others need a new key before this device encrypts with it: switch
        // a moment after everyone it can reach has it, as matrix-js-sdk
        // does. Until then this device keeps the key they already have.
        // Devices it cannot reach yet (refused, unknown, or a send that
        // failed) do not hold the switch up past the next round; they get
        // the key when a retry reaches them.
        if let Some(at) = rotated
            && (at.elapsed() >= MEMBER_POLL
                || outbound
                    .undelivered(&other_participants)
                    .iter()
                    .all(|participant| retries.contains_key(&participant.identity())))
        {
            rotated = None;
            switch = Some((
                tokio::time::Instant::now() + keys::ROLLOUT_DELAY,
                outbound.key.clone(),
            ));
        }

        pending.retain(|received| {
            !deliver(received, &members) && received.at.elapsed() < PENDING_KEY_LIFETIME
        });

        if wait(&stop, &changed, &mut keys_in, &mut pending, &switch).await {
            return;
        }
    }
}

/// Waits for a membership change, the poll interval, keys or the key
/// switch; true when the call ended.
async fn wait(
    stop: &CancellationToken,
    changed: &Notify,
    keys_in: &mut mpsc::UnboundedReceiver<Received>,
    pending: &mut Vec<Received>,
    switch: &Option<(tokio::time::Instant, MediaKey)>,
) -> bool {
    let poll = tokio::time::Instant::now() + MEMBER_POLL;
    let until = switch.as_ref().map_or(poll, |(at, _)| poll.min(*at));
    tokio::select! {
        _ = stop.cancelled() => true,
        _ = changed.notified() => false,
        _ = tokio::time::sleep_until(until) => false,
        received = keys_in.recv() => match received {
            Some(received) => {
                hold(pending, received);
                while let Ok(received) = keys_in.try_recv() {
                    hold(pending, received);
                }
                false
            }
            None => true,
        },
    }
}

/// Keeps a key until its sender's membership is known, within the limits.
fn hold(pending: &mut Vec<Received>, received: Received) {
    let same_device = |other: &Received| {
        other.sender == received.sender && other.key.device_id == received.key.device_id
    };
    if pending.iter().filter(|other| same_device(other)).count() >= PENDING_KEYS_PER_DEVICE
        && let Some(oldest) = pending.iter().position(same_device)
    {
        pending.remove(oldest);
    }
    if pending.len() >= PENDING_KEYS {
        pending.remove(0);
    }
    pending.push(received);
}

/// Who a key was sent to, and who Bloat's key sharing policy refused it to.
/// Anyone else is tried again.
#[derive(Default)]
struct Delivery {
    sent: Vec<Participant>,
    refused: Vec<Participant>,
}

/// Sends `key` to the devices of `participants` that Bloat's key sharing
/// policy allows.
async fn send_key(
    client: &Client,
    room: &Room,
    own: &Participant,
    key: &MediaKey,
    participants: &[Participant],
) -> Delivery {
    let content = keys::key_content(room.room_id().as_str(), own, key);
    let Ok(raw) = Raw::new(&content).map(Raw::cast_unchecked::<AnyToDeviceEventContent>) else {
        return Delivery::default();
    };
    let encryption = client.encryption();
    let mut devices = Vec::new();
    let mut found = Vec::new();
    for participant in participants {
        let (Ok(user_id), Ok(device_id)) = (
            OwnedUserId::try_from(participant.user_id.as_str()),
            Ok::<_, ()>(OwnedDeviceId::from(participant.device_id.as_str())),
        ) else {
            continue;
        };
        if let Ok(Some(device)) = encryption.get_device(&user_id, &device_id).await {
            devices.push(device);
            found.push(participant.clone());
        }
    }
    if devices.is_empty() {
        return Delivery::default();
    }
    let Ok(failures) = encryption
        .encrypt_and_send_raw_to_device(
            devices.iter().collect(),
            keys::KEYS_EVENT_TYPE,
            raw,
            CollectStrategy::IdentityBasedStrategy,
        )
        .await
    else {
        return Delivery::default();
    };
    let (refused, sent) = found.into_iter().partition(|participant: &Participant| {
        failures.iter().any(|(user, device)| {
            user.as_str() == participant.user_id && device.as_str() == participant.device_id
        })
    });
    Delivery { sent, refused }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn memberships_are_extended_before_each_period_ends() {
        let period = membership::EXPIRES.as_millis() as u64;
        let headroom = membership::EXPIRY_HEADROOM.as_millis() as u64;
        assert_eq!(renew_at(1_000, 1), 1_000 + period - headroom);
        assert_eq!(renew_at(1_000, 2), 1_000 + 2 * period - headroom);
        assert!(renew_at(1_000, 2) > 1_000 + period, "past the first expiry");
    }

    #[test]
    fn a_present_membership_is_extended_and_a_lost_one_sent_again() {
        let period = membership::EXPIRES.as_millis() as u64;
        let due = renew_at(1_000, 1);
        // Present and well within its period: nothing to do.
        assert_eq!(
            next_step(Some(true), true, false, 1_000, 1_000, 1),
            Step::Wait
        );
        // Present and about to expire: extended, which a present membership
        // always is in a call that lasts.
        assert_eq!(
            next_step(Some(true), true, false, due, 1_000, 1),
            Step::Extend
        );
        assert_eq!(next_step(None, true, false, due, 1_000, 1), Step::Extend);
        assert_eq!(
            next_step(Some(true), true, false, renew_at(1_000, 2), 1_000, 2),
            Step::Extend
        );
        assert_eq!(
            next_step(Some(true), true, false, 1_000 + period, 1_000, 2),
            Step::Wait
        );
        // Gone after it was seen, or overdue: sent again.
        assert_eq!(
            next_step(Some(false), true, false, 1_000, 1_000, 1),
            Step::Rejoin
        );
        assert_eq!(
            next_step(Some(false), false, true, 1_000, 1_000, 1),
            Step::Rejoin
        );
        // Not arrived yet, even when due.
        assert_eq!(
            next_step(Some(false), false, false, due, 1_000, 1),
            Step::Wait
        );
    }
}
