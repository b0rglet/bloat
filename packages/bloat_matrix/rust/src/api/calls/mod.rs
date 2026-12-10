//! Native MatrixRTC room calls: membership, media keys and the LiveKit grant.
//! The media itself (LiveKit and WebRTC) attaches to a joined [`RtcCall`].
//! See docs/calls-plan.md.

pub(crate) mod keys;
#[cfg(any(target_os = "macos", target_os = "ios"))]
pub mod media;
pub(crate) mod membership;
pub(crate) mod transport;

#[cfg(test)]
mod fixture_tests;

use std::{
    collections::HashMap,
    sync::Arc,
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};

use matrix_sdk::{
    Client, Room,
    deserialized_responses::EncryptionInfo,
    event_handler::EventHandlerHandle,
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
    handlers: Vec<EventHandlerHandle>,
    tasks: Vec<tokio::task::JoinHandle<()>>,
}

impl RtcCall {
    /// Joins `room`'s call: schedules the leave where the server supports it,
    /// sends this device's membership, starts sharing keys and gets the
    /// LiveKit grant. Updates arrive on the returned receiver.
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
            service.as_str(),
            intent,
            Some(own.created_ts),
        );

        // Listen before joining: others send keys as soon as they see us.
        let stop = CancellationToken::new();
        let (updates, receiver) = mpsc::unbounded_channel();
        let changed = Arc::new(Notify::new());
        let (keys_in, keys_out) = mpsc::unbounded_channel();
        let handlers = vec![
            client.add_room_event_handler(&room_id, {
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
            }),
            client.add_event_handler({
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
            }),
        ];

        let delayed = membership::supports_delayed_events(&client).await;
        let delay_id = if delayed {
            match membership::schedule_leave(&client, &room_id, &state_key).await {
                Ok(id) => Some(id),
                Err(error) => {
                    for handle in handlers {
                        client.remove_event_handler(handle);
                    }
                    return Err(network_error(&error, "Could not join the call."));
                }
            }
        } else {
            None
        };
        let unregister = |client: &Client, handlers: Vec<EventHandlerHandle>| {
            for handle in handlers {
                client.remove_event_handler(handle);
            }
        };
        if let Err(error) = membership::send_membership(&room, &state_key, &content).await {
            unregister(&client, handlers);
            if let Some(id) = &delay_id {
                let _ = membership::update_leave(&client, id, UpdateAction::Cancel).await;
            }
            return Err(join_error(&error));
        }
        let delay_id = Arc::new(Mutex::new(delay_id));

        let grant = match transport::request_grant(&client, &service, room_id.as_str()).await {
            Ok(grant) => grant,
            Err(error) => {
                unregister(&client, handlers);
                leave_membership(&client, &room, &state_key, &delay_id).await;
                return Err(error);
            }
        };

        let mut tasks = Vec::new();
        if delayed {
            tasks.push(tokio::spawn(keep_leave_scheduled(
                client.clone(),
                room_id.clone(),
                state_key.clone(),
                delay_id.clone(),
                stop.clone(),
            )));
        }
        tasks.push(tokio::spawn(refresh_membership(
            room.clone(),
            state_key.clone(),
            content,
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
        for handle in self.handlers.drain(..) {
            self.client.remove_event_handler(handle);
        }
        for task in self.tasks.drain(..) {
            let _ = task.await;
        }
        leave_membership(&self.client, &self.room, &self.state_key, &self.delay_id).await;
    }
}

impl Drop for RtcCall {
    fn drop(&mut self) {
        // Without `leave`, the scheduled leave (or the membership's expiry)
        // ends the membership.
        self.stop.cancel();
        for handle in self.handlers.drain(..) {
            self.client.remove_event_handler(handle);
        }
    }
}

/// A refused membership usually means the room's power levels keep this
/// user out of calls; other failures may pass.
fn join_error(error: &matrix_sdk::Error) -> CoreError {
    match error
        .as_client_api_error()
        .and_then(|error| error.error_kind())
    {
        Some(matrix_sdk::ruma::api::error::ErrorKind::Forbidden) => CoreError::new(
            CoreErrorKind::InvalidInput,
            "This room does not let you join calls.",
            false,
        ),
        _ => CoreError::new(
            CoreErrorKind::Network,
            "Could not join the call.",
            matches!(error, matrix_sdk::Error::Http(error) if super::errors::http_is_retryable(error)),
        ),
    }
}

fn network_error(error: &matrix_sdk::HttpError, message: &str) -> CoreError {
    CoreError::new(
        CoreErrorKind::Network,
        message,
        super::errors::http_is_retryable(error),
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

/// Restarts the scheduled leave until the call ends; schedules a new one if
/// the server dropped it.
async fn keep_leave_scheduled(
    client: Client,
    room_id: matrix_sdk::ruma::OwnedRoomId,
    state_key: String,
    delay_id: Arc<Mutex<Option<String>>>,
    stop: CancellationToken,
) {
    // The server may have cancelled the leave when the membership was sent,
    // so the first check is immediate.
    let mut first = true;
    loop {
        if !first {
            tokio::select! {
                _ = stop.cancelled() => return,
                _ = tokio::time::sleep(membership::LEAVE_RESTART) => {}
            }
        }
        first = false;
        let mut current = delay_id.lock().await;
        let restarted = match current.as_deref() {
            Some(id) => membership::update_leave(&client, id, UpdateAction::Restart).await,
            None => Ok(()),
        };
        if (current.is_none() || restarted.as_ref().is_err_and(membership::leave_is_gone))
            && let Ok(id) = membership::schedule_leave(&client, &room_id, &state_key).await
        {
            *current = Some(id);
        }
    }
}

/// Sends the membership again before it expires.
async fn refresh_membership(
    room: Room,
    state_key: String,
    content: Value,
    stop: CancellationToken,
) {
    let period = membership::EXPIRES - membership::EXPIRY_HEADROOM;
    loop {
        tokio::select! {
            _ = stop.cancelled() => return,
            _ = tokio::time::sleep(period) => {}
        }
        let _ = membership::send_membership(&room, &state_key, &content).await;
    }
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
        let Ok(current) = membership::members(&room, now_ms()).await else {
            if wait(&stop, &changed, &mut keys_in, &mut pending).await {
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
                    outbound = OutboundKey::new(key.clone());
                    outbound.audience.extend(everyone);
                    // Others need the key before this device encrypts with it.
                    let updates = updates.clone();
                    let stop = stop.clone();
                    tokio::spawn(async move {
                        tokio::select! {
                            _ = stop.cancelled() => {}
                            _ = tokio::time::sleep(keys::ROLLOUT_DELAY) => {
                                let _ = updates.send(CallUpdate::OwnKey(key));
                            }
                        }
                    });
                }
            }
        }

        // New audience members, and earlier failures (a device whose keys
        // were not known yet), get the current key.
        let undelivered = outbound.undelivered(&other_participants);
        if !undelivered.is_empty() {
            let sent = send_key(&client, &room, &own, &outbound.key, &undelivered).await;
            outbound.delivered.extend(sent);
        }

        pending.retain(|received| {
            !deliver(received, &members) && received.at.elapsed() < PENDING_KEY_LIFETIME
        });

        if wait(&stop, &changed, &mut keys_in, &mut pending).await {
            return;
        }
    }
}

/// Waits for a membership change, the poll interval or keys; true when the
/// call ended.
async fn wait(
    stop: &CancellationToken,
    changed: &Notify,
    keys_in: &mut mpsc::UnboundedReceiver<Received>,
    pending: &mut Vec<Received>,
) -> bool {
    tokio::select! {
        _ = stop.cancelled() => true,
        _ = changed.notified() => false,
        _ = tokio::time::sleep(MEMBER_POLL) => false,
        received = keys_in.recv() => match received {
            Some(received) => {
                pending.push(received);
                while let Ok(received) = keys_in.try_recv() {
                    pending.push(received);
                }
                false
            }
            None => true,
        },
    }
}

/// Sends `key` to the devices of `participants` that Bloat's key sharing
/// policy allows; returns the participants that were sent it.
async fn send_key(
    client: &Client,
    room: &Room,
    own: &Participant,
    key: &MediaKey,
    participants: &[Participant],
) -> Vec<Participant> {
    let content = keys::key_content(room.room_id().as_str(), own, key);
    let Ok(raw) = Raw::new(&content).map(Raw::cast_unchecked::<AnyToDeviceEventContent>) else {
        return Vec::new();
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
        return Vec::new();
    }
    let failures = match encryption
        .encrypt_and_send_raw_to_device(
            devices.iter().collect(),
            keys::KEYS_EVENT_TYPE,
            raw,
            CollectStrategy::IdentityBasedStrategy,
        )
        .await
    {
        Ok(failures) => failures,
        Err(_) => return Vec::new(),
    };
    found
        .into_iter()
        .filter(|participant| {
            !failures.iter().any(|(user, device)| {
                user.as_str() == participant.user_id && device.as_str() == participant.device_id
            })
        })
        .collect()
}
