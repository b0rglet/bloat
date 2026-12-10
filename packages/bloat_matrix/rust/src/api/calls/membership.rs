//! Room call membership, in the form matrix-js-sdk (Element Call, Element X)
//! sends and reads: one `org.matrix.msc3401.call.member` state event per
//! device. Leaving replaces it with empty content.
//!
//! Where the homeserver supports MSC4140, a delayed "leave" for the same state
//! key is scheduled before joining and restarted while Bloat runs, so the
//! server ends a crashed client's membership. Other servers only see the
//! membership's `expires`, which Bloat refreshes. A server that ignores the
//! delay would apply the leave at once, so delays are only used when the
//! server advertises `org.matrix.msc4140`.

use std::time::Duration;

use matrix_sdk::{
    Client, Room,
    ruma::{
        OwnedRoomId, RoomVersionId,
        api::client::delayed_events::{
            DelayParameters, delayed_state_event, update_delayed_event::UpdateAction,
        },
        events::{AnyStateEventContent, StateEventType},
        serde::Raw,
    },
};
use serde_json::{Value, json};

use super::keys::Participant;

pub(crate) const MEMBER_EVENT_TYPE: &str = "org.matrix.msc3401.call.member";
pub(crate) const DELAYED_EVENTS_FEATURE: &str = "org.matrix.msc4140";

/// Bloat advertises itself in the membership's `capabilities`, which other
/// clients ignore, so Bloat participants can pick Bloat-only media settings.
pub(crate) const BLOAT_CAPABILITY: &str = "dev.slopbot.bloat.media.v1";

/// How long a membership counts before it must be sent again.
pub(crate) const EXPIRES: Duration = Duration::from_secs(4 * 60 * 60);
/// Sent again this long before it would expire.
pub(crate) const EXPIRY_HEADROOM: Duration = Duration::from_secs(10 * 60);
/// The server ends the membership this long after Bloat stops restarting the
/// delayed leave.
pub(crate) const LEAVE_DELAY: Duration = Duration::from_secs(8);
pub(crate) const LEAVE_RESTART: Duration = Duration::from_secs(5);

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CallIntent {
    Audio,
    Video,
}

impl CallIntent {
    fn as_str(self) -> &'static str {
        match self {
            Self::Audio => "audio",
            Self::Video => "video",
        }
    }
}

/// The state key for a device's room-call membership.
pub(crate) fn state_key(
    user_id: &str,
    device_id: &str,
    room_version: Option<&RoomVersionId>,
) -> String {
    let key = format!("{user_id}_{device_id}_m.call");
    // Room versions with owned state keys (MSC3757/MSC3779) take the key as is.
    let owned = room_version.is_some_and(|version| {
        let version = version.as_str();
        ["org.matrix.msc3757", "org.matrix.msc3779"]
            .iter()
            .any(|prefix| {
                version.strip_prefix(prefix).is_some_and(|rest| {
                    !rest.starts_with(|c: char| c.is_ascii_alphanumeric() || c == '_')
                })
            })
    });
    if owned { key } else { format!("_{key}") }
}

/// This device's membership content, as `makeMyMembership` builds it. The
/// membership lasts `expires` from `created_ts`: matrix-js-sdk extends it
/// by whole `EXPIRES` periods rather than moving `created_ts`.
pub(crate) fn join_content(
    own: &Participant,
    room_id: &str,
    service_url: &str,
    intent: CallIntent,
    created_ts: Option<u64>,
    expires: Duration,
) -> Value {
    let mut content = json!({
        "application": "m.call",
        "call_id": "",
        "scope": "m.room",
        "device_id": own.device_id,
        "membershipID": own.identity(),
        "expires": expires.as_millis() as u64,
        "m.call.intent": intent.as_str(),
        "capabilities": [BLOAT_CAPABILITY],
        "focus_active": { "type": "livekit", "focus_selection": "multi_sfu" },
        "foci_preferred": [{
            "type": "livekit",
            "livekit_service_url": service_url,
            "livekit_alias": room_id,
        }],
    });
    if let Some(created_ts) = created_ts {
        content["created_ts"] = json!(created_ts);
    }
    content
}

/// Another device's current membership, read from room state.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct Member {
    pub(crate) participant: Participant,
    pub(crate) service_url: Option<String>,
    pub(crate) intent: Option<String>,
    pub(crate) bloat: bool,
}

/// Reads one membership state event. Left, expired, malformed and
/// non-room-call memberships, and keys another user could not have sent, are
/// `None`.
pub(crate) fn parse_member(
    event: &Value,
    room_version: Option<&RoomVersionId>,
    now_ms: u64,
) -> Option<Member> {
    let sender = event.get("sender")?.as_str()?;
    let key = event.get("state_key")?.as_str()?;
    let content = event.get("content")?.as_object()?;
    if content.get("application")?.as_str()? != "m.call"
        || !content.get("call_id")?.as_str()?.is_empty()
        || content
            .get("scope")
            .and_then(Value::as_str)
            .is_some_and(|scope| scope != "m.room")
    {
        return None;
    }
    let device_id = content
        .get("device_id")?
        .as_str()
        .filter(|id| !id.is_empty())?;
    if key != state_key(sender, device_id, room_version) {
        return None;
    }
    content.get("focus_active")?.get("type")?.as_str()?;
    let origin_ts = event
        .get("origin_server_ts")
        .and_then(Value::as_u64)
        .unwrap_or(now_ms);
    let created_ts = content
        .get("created_ts")
        .and_then(Value::as_u64)
        .unwrap_or(origin_ts);
    let expires = content
        .get("expires")
        .and_then(Value::as_u64)
        .unwrap_or(EXPIRES.as_millis() as u64);
    if created_ts.saturating_add(expires) <= now_ms {
        return None;
    }
    let service_url = content
        .get("foci_preferred")
        .and_then(Value::as_array)
        .and_then(|foci| {
            foci.iter().find_map(|focus| {
                (focus.get("type")?.as_str()? == "livekit").then(|| {
                    focus
                        .get("livekit_service_url")?
                        .as_str()
                        .map(str::to_owned)
                })?
            })
        });
    let bloat = content
        .get("capabilities")
        .and_then(Value::as_array)
        .is_some_and(|caps| {
            caps.iter()
                .any(|cap| cap.as_str() == Some(BLOAT_CAPABILITY))
        });
    Some(Member {
        participant: Participant {
            user_id: sender.to_owned(),
            device_id: device_id.to_owned(),
            created_ts,
        },
        service_url,
        intent: content
            .get("m.call.intent")
            .and_then(Value::as_str)
            .map(str::to_owned),
        bloat,
    })
}

/// The current memberships in `room`, oldest first.
pub(crate) async fn members(room: &Room, now_ms: u64) -> matrix_sdk::Result<Vec<Member>> {
    let version = room.clone_info().room_version().cloned();
    let events = room
        .get_state_events(StateEventType::from(MEMBER_EVENT_TYPE))
        .await?;
    let mut members: Vec<Member> = events
        .iter()
        .filter_map(|event| match event {
            matrix_sdk::deserialized_responses::RawAnySyncOrStrippedState::Sync(raw) => {
                raw.deserialize_as::<Value>().ok()
            }
            matrix_sdk::deserialized_responses::RawAnySyncOrStrippedState::Stripped(_) => None,
        })
        .filter_map(|event| parse_member(&event, version.as_ref(), now_ms))
        .collect();
    members.sort_by(|a, b| {
        (
            a.participant.created_ts,
            &a.participant.user_id,
            &a.participant.device_id,
        )
            .cmp(&(
                b.participant.created_ts,
                &b.participant.user_id,
                &b.participant.device_id,
            ))
    });
    Ok(members)
}

pub(crate) async fn supports_delayed_events(client: &Client) -> bool {
    client.unstable_features().await.is_ok_and(|features| {
        features
            .iter()
            .any(|f| f.as_str() == DELAYED_EVENTS_FEATURE)
    })
}

fn empty_content() -> Raw<AnyStateEventContent> {
    Raw::new(&json!({}))
        .expect("empty JSON object")
        .cast_unchecked()
}

/// Schedules this device's leave; returns the delay ID to restart or send.
pub(crate) async fn schedule_leave(
    client: &Client,
    room_id: &OwnedRoomId,
    state_key: &str,
) -> matrix_sdk::HttpResult<String> {
    let request = delayed_state_event::unstable::Request::new_raw(
        room_id.clone(),
        state_key.to_owned(),
        StateEventType::from(MEMBER_EVENT_TYPE),
        DelayParameters::Timeout {
            timeout: LEAVE_DELAY,
        },
        empty_content(),
    );
    Ok(client.send(request).await?.delay_id)
}

/// Restarts, sends or cancels a scheduled leave. Servers that predate the
/// action in the path take it in the body, as matrix-js-sdk falls back.
pub(crate) async fn update_leave(
    client: &Client,
    delay_id: &str,
    action: UpdateAction,
) -> matrix_sdk::HttpResult<()> {
    use matrix_sdk::ruma::api::client::delayed_events::update_delayed_event::{
        unstable_v1, unstable_v2,
    };
    match client
        .send(unstable_v2::Request::new(
            delay_id.to_owned(),
            action.clone(),
        ))
        .await
    {
        Ok(_) => Ok(()),
        Err(error)
            if matches!(
                error.client_api_error_kind(),
                Some(matrix_sdk::ruma::api::error::ErrorKind::Unrecognized)
            ) =>
        {
            client
                .send(unstable_v1::Request::new(delay_id.to_owned(), action))
                .await
                .map(|_| ())
        }
        Err(error) => Err(error),
    }
}

/// Whether a failed restart means the scheduled leave no longer exists.
pub(crate) fn leave_is_gone(error: &matrix_sdk::HttpError) -> bool {
    matches!(
        error.client_api_error_kind(),
        Some(matrix_sdk::ruma::api::error::ErrorKind::NotFound)
    )
}

pub(crate) async fn send_membership(
    room: &Room,
    state_key: &str,
    content: &Value,
) -> matrix_sdk::Result<()> {
    room.send_state_event_raw(MEMBER_EVENT_TYPE, state_key, content.clone())
        .await
        .map(|_| ())
}

pub(crate) async fn send_leave(room: &Room, state_key: &str) -> matrix_sdk::Result<()> {
    room.send_state_event_raw(MEMBER_EVENT_TYPE, state_key, json!({}))
        .await
        .map(|_| ())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn alice() -> Participant {
        Participant {
            user_id: "@alice:example.org".to_owned(),
            device_id: "ALICE".to_owned(),
            created_ts: 0,
        }
    }

    #[test]
    fn state_keys_follow_the_room_version() {
        assert_eq!(
            state_key("@a:x", "DEV", Some(&RoomVersionId::V11)),
            "_@a:x_DEV_m.call"
        );
        let owned = RoomVersionId::try_from("org.matrix.msc3757.11").unwrap();
        assert_eq!(state_key("@a:x", "DEV", Some(&owned)), "@a:x_DEV_m.call");
        let lookalike = RoomVersionId::try_from("org.matrix.msc37570").unwrap();
        assert_eq!(
            state_key("@a:x", "DEV", Some(&lookalike)),
            "_@a:x_DEV_m.call"
        );
    }

    fn event(content: Value) -> Value {
        json!({
            "type": MEMBER_EVENT_TYPE,
            "sender": "@alice:example.org",
            "state_key": "_@alice:example.org_ALICE_m.call",
            "origin_server_ts": 1_000,
            "content": content,
        })
    }

    #[test]
    fn our_join_content_reads_back_as_a_bloat_member() {
        let content = join_content(
            &alice(),
            "!r:example.org",
            "http://127.0.0.1:1",
            CallIntent::Audio,
            None,
            EXPIRES,
        );
        let member = parse_member(&event(content), None, 2_000).unwrap();
        assert_eq!(
            member.participant.created_ts, 1_000,
            "origin_server_ts without created_ts"
        );
        assert_eq!(member.service_url.as_deref(), Some("http://127.0.0.1:1"));
        assert_eq!(member.intent.as_deref(), Some("audio"));
        assert!(member.bloat);

        let refreshed = join_content(
            &alice(),
            "!r:example.org",
            "http://127.0.0.1:1",
            CallIntent::Video,
            Some(500),
            EXPIRES,
        );
        assert_eq!(
            parse_member(&event(refreshed), None, 2_000)
                .unwrap()
                .participant
                .created_ts,
            500
        );

        // A membership extended once is still current after the first
        // period, and only then.
        let hours = EXPIRES.as_millis() as u64;
        let extended = join_content(
            &alice(),
            "!r:example.org",
            "http://127.0.0.1:1",
            CallIntent::Audio,
            Some(500),
            EXPIRES * 2,
        );
        assert!(parse_member(&event(extended.clone()), None, 500 + hours + 1).is_some());
        assert!(parse_member(&event(extended), None, 500 + 2 * hours).is_none());
    }

    #[test]
    fn left_expired_foreign_and_other_calls_are_not_members() {
        let joined = join_content(
            &alice(),
            "!r:x",
            "http://s",
            CallIntent::Audio,
            None,
            EXPIRES,
        );
        assert!(
            parse_member(&event(json!({})), None, 2_000).is_none(),
            "left"
        );
        assert!(
            parse_member(
                &event(joined.clone()),
                None,
                1_000 + EXPIRES.as_millis() as u64
            )
            .is_none(),
            "expired"
        );
        let mut other_device = event(joined.clone());
        other_device["content"]["device_id"] = json!("MALLORY");
        assert!(
            parse_member(&other_device, None, 2_000).is_none(),
            "key for another device"
        );
        let mut forged = event(joined.clone());
        forged["sender"] = json!("@mallory:example.org");
        assert!(
            parse_member(&forged, None, 2_000).is_none(),
            "key for another user"
        );
        let mut thread_call = event(joined);
        thread_call["content"]["call_id"] = json!("abc");
        assert!(
            parse_member(&thread_call, None, 2_000).is_none(),
            "not the room call"
        );
    }

    #[test]
    fn element_call_memberships_are_members_without_the_bloat_capability() {
        let content = json!({
            "application": "m.call", "call_id": "", "scope": "m.room", "device_id": "ALICE",
            "expires": 14_400_000, "m.call.intent": "video",
            "focus_active": { "type": "livekit", "focus_selection": "multi_sfu" },
            "foci_preferred": [{ "type": "livekit", "livekit_service_url": "https://lk.example.org", "livekit_alias": "!r:x" }],
        });
        let member = parse_member(&event(content), None, 2_000).unwrap();
        assert!(!member.bloat);
        assert_eq!(
            member.service_url.as_deref(),
            Some("https://lk.example.org")
        );
    }
}
