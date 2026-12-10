//! Call media keys, as MatrixRTC clients exchange them (matrix-js-sdk's
//! `RTCEncryptionManager` and `ToDeviceKeyTransport`).
//!
//! Every participant encrypts its own media with a 16-byte key and sends that
//! key, Olm-encrypted, to each other participant's device as an
//! `io.element.call.encryption_keys` to-device message. A key carries an index
//! (0–255, wrapping) so receivers can hold several while a new one rolls out.
//! The sender makes a new key when anyone leaves, and when someone joins after
//! the current key's grace period; otherwise new participants get the current
//! key. Keys sent in the clear are ignored.

use std::{
    collections::HashSet,
    time::{Duration, Instant},
};

use base64::{
    Engine as _,
    engine::general_purpose::{STANDARD, STANDARD_NO_PAD},
};
use serde_json::{Value, json};

pub(crate) const KEYS_EVENT_TYPE: &str = "io.element.call.encryption_keys";

/// A key younger than this is shared with new participants instead of being
/// replaced, so a burst of joins costs one key.
pub(crate) const ROTATION_GRACE: Duration = Duration::from_secs(10);

/// How long a new key is sent before this device encrypts with it, so the
/// other participants have it when the first frame arrives.
pub(crate) const ROLLOUT_DELAY: Duration = Duration::from_secs(1);

pub(crate) const KEY_LENGTH: usize = 16;

/// One participant device in a call, as its membership identifies it. A
/// membership sent again with a different `created_ts` is a new participant.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub(crate) struct Participant {
    pub(crate) user_id: String,
    pub(crate) device_id: String,
    pub(crate) created_ts: u64,
}

impl Participant {
    /// The LiveKit participant identity for a `livekit_service_url`
    /// transport.
    pub(crate) fn identity(&self) -> String {
        format!("{}:{}", self.user_id, self.device_id)
    }
}

#[derive(Clone, PartialEq, Eq)]
pub struct MediaKey {
    pub index: u8,
    pub key: [u8; KEY_LENGTH],
}

/// Shows the index only: a key in a log would decrypt the call's media.
impl std::fmt::Debug for MediaKey {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("MediaKey")
            .field("index", &self.index)
            .finish_non_exhaustive()
    }
}

impl MediaKey {
    pub(crate) fn random(index: u8) -> Result<Self, getrandom::Error> {
        let mut key = [0; KEY_LENGTH];
        getrandom::fill(&mut key)?;
        Ok(Self { index, key })
    }
}

/// This device's current key: who it is for, and who has received it.
#[derive(Debug)]
pub(crate) struct OutboundKey {
    pub(crate) key: MediaKey,
    pub(crate) created: Instant,
    /// The participants the key is for. Changes to this set decide rotation.
    pub(crate) audience: HashSet<Participant>,
    /// Those the key reached; the rest of the audience is sent it again.
    pub(crate) delivered: HashSet<Participant>,
}

impl OutboundKey {
    pub(crate) fn new(key: MediaKey) -> Self {
        Self {
            key,
            created: Instant::now(),
            audience: HashSet::new(),
            delivered: HashSet::new(),
        }
    }

    /// Audience members still present who have not received the key.
    pub(crate) fn undelivered(&self, others: &[Participant]) -> Vec<Participant> {
        others
            .iter()
            .filter(|p| self.audience.contains(*p) && !self.delivered.contains(*p))
            .cloned()
            .collect()
    }
}

/// What to do with this device's key after the participants changed.
#[derive(Debug, PartialEq, Eq)]
pub(crate) enum KeyPlan {
    /// Nothing changed for the key.
    Keep,
    /// Send the current key to these new participants.
    Share(Vec<Participant>),
    /// Make the next key and send it to all of these participants.
    Rotate(Vec<Participant>),
}

/// Decides how this device's key follows a change in `others`, the other
/// participants' devices.
pub(crate) fn plan(outbound: &OutboundKey, others: &[Participant], now: Instant) -> KeyPlan {
    let current: HashSet<&Participant> = others.iter().collect();
    let left = outbound.audience.iter().any(|p| !current.contains(p));
    let joined: Vec<Participant> = others
        .iter()
        .filter(|p| !outbound.audience.contains(*p))
        .cloned()
        .collect();
    if left {
        KeyPlan::Rotate(others.to_vec())
    } else if joined.is_empty() {
        KeyPlan::Keep
    } else if now.saturating_duration_since(outbound.created) < ROTATION_GRACE {
        KeyPlan::Share(joined)
    } else {
        KeyPlan::Rotate(others.to_vec())
    }
}

pub(crate) fn next_index(previous: Option<u8>) -> u8 {
    previous.map_or(0, |index| index.wrapping_add(1))
}

/// The to-device content carrying `key` from this device.
pub(crate) fn key_content(room_id: &str, own: &Participant, key: &MediaKey) -> Value {
    let media_key = json!({ "index": key.index, "key": STANDARD.encode(key.key) });
    json!({
        "room_id": room_id,
        "member_id": own.identity(),
        "media_key": media_key,
        "keys": media_key,
        "member": { "claimed_device_id": own.device_id, "id": own.identity() },
    })
}

/// A key another device sent, before its sender is matched to a membership.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct ReceivedKey {
    pub(crate) device_id: String,
    pub(crate) member_id: Option<String>,
    pub(crate) key: MediaKey,
}

/// Reads a key event for `room_id`; anything malformed or for another room
/// is ignored, as matrix-js-sdk ignores it.
pub(crate) fn parse_key_content(content: &Value, room_id: &str) -> Option<ReceivedKey> {
    if content.get("room_id")?.as_str()? != room_id {
        return None;
    }
    let media_key = content
        .get("media_key")
        .and_then(parse_media_key)
        .or_else(|| content.get("keys").and_then(parse_media_key))?;
    let member_id = match content
        .get("member_id")
        .or_else(|| content.get("member").and_then(|member| member.get("id")))
    {
        Some(Value::String(id)) => Some(id.clone()),
        Some(_) => return None,
        None => None,
    };
    let device_id = content
        .get("member")?
        .get("claimed_device_id")?
        .as_str()
        .filter(|id| !id.is_empty())?
        .to_owned();
    Some(ReceivedKey {
        device_id,
        member_id,
        key: media_key,
    })
}

fn parse_media_key(value: &Value) -> Option<MediaKey> {
    let index = u8::try_from(value.get("index")?.as_u64()?).ok()?;
    let encoded = value.get("key")?.as_str()?;
    let bytes = STANDARD
        .decode(encoded)
        .or_else(|_| STANDARD_NO_PAD.decode(encoded))
        .ok()?;
    let key = <[u8; KEY_LENGTH]>::try_from(bytes.as_slice()).ok()?;
    Some(MediaKey { index, key })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn participant(user: &str, device: &str, created_ts: u64) -> Participant {
        Participant {
            user_id: user.to_owned(),
            device_id: device.to_owned(),
            created_ts,
        }
    }

    fn outbound(created: Instant, audience: &[Participant]) -> OutboundKey {
        OutboundKey {
            key: MediaKey {
                index: 3,
                key: [7; KEY_LENGTH],
            },
            created,
            audience: audience.iter().cloned().collect(),
            delivered: HashSet::new(),
        }
    }

    #[test]
    fn a_young_key_is_shared_with_joiners_and_an_old_one_rotates() {
        let start = Instant::now();
        let bob = participant("@bob:example.org", "BOB", 1);
        let carol = participant("@carol:example.org", "CAROL", 2);
        let key = outbound(start, std::slice::from_ref(&bob));
        let others = [bob.clone(), carol.clone()];

        assert_eq!(plan(&key, &others, start), KeyPlan::Share(vec![carol]));
        assert_eq!(
            plan(&key, &others, start + ROTATION_GRACE),
            KeyPlan::Rotate(others.to_vec())
        );
        assert_eq!(plan(&key, std::slice::from_ref(&bob), start), KeyPlan::Keep);
    }

    #[test]
    fn anyone_leaving_or_rejoining_rotates_the_key() {
        let start = Instant::now();
        let bob = participant("@bob:example.org", "BOB", 1);
        let carol = participant("@carol:example.org", "CAROL", 2);
        let key = outbound(start, &[bob.clone(), carol.clone()]);

        assert_eq!(
            plan(&key, std::slice::from_ref(&bob), start),
            KeyPlan::Rotate(vec![bob.clone()])
        );
        // A new created_ts is a new membership: the old one left.
        let rejoined = participant("@carol:example.org", "CAROL", 3);
        assert_eq!(
            plan(&key, &[bob.clone(), rejoined.clone()], start),
            KeyPlan::Rotate(vec![bob, rejoined])
        );
    }

    #[test]
    fn failed_deliveries_are_retried_without_rotating() {
        let start = Instant::now();
        let bob = participant("@bob:example.org", "BOB", 1);
        let carol = participant("@carol:example.org", "CAROL", 2);
        let mut key = outbound(start, &[bob.clone(), carol.clone()]);
        key.delivered.insert(bob.clone());
        let others = [bob, carol.clone()];

        // Long after the grace period, an undelivered member is not a joiner.
        assert_eq!(
            plan(&key, &others, start + ROTATION_GRACE * 6),
            KeyPlan::Keep
        );
        assert_eq!(key.undelivered(&others), vec![carol]);
    }

    #[test]
    fn indexes_wrap_after_255() {
        assert_eq!(next_index(None), 0);
        assert_eq!(next_index(Some(4)), 5);
        assert_eq!(next_index(Some(255)), 0);
    }

    #[test]
    fn key_content_round_trips_in_the_matrix_js_sdk_shape() {
        let own = participant("@alice:example.org", "ALICE", 9);
        let key = MediaKey {
            index: 2,
            key: *b"0123456789abcdef",
        };
        let content = key_content("!room:example.org", &own, &key);

        assert_eq!(content["media_key"]["key"], "MDEyMzQ1Njc4OWFiY2RlZg==");
        assert_eq!(content["media_key"], content["keys"]);
        assert_eq!(content["member"]["id"], "@alice:example.org:ALICE");
        assert_eq!(
            parse_key_content(&content, "!room:example.org"),
            Some(ReceivedKey {
                device_id: "ALICE".to_owned(),
                member_id: Some("@alice:example.org:ALICE".to_owned()),
                key,
            })
        );
        assert_eq!(parse_key_content(&content, "!other:example.org"), None);
    }

    #[test]
    fn malformed_keys_are_ignored() {
        let base = json!({
            "room_id": "!r:x",
            "media_key": { "index": 1, "key": STANDARD_NO_PAD.encode([1u8; KEY_LENGTH]) },
            "member": { "claimed_device_id": "DEV" },
        });
        assert!(
            parse_key_content(&base, "!r:x").is_some(),
            "unpadded keys are accepted"
        );

        for broken in [
            json!({ "room_id": "!r:x", "media_key": { "index": 1, "key": "AAAA" }, "member": { "claimed_device_id": "DEV" } }),
            json!({ "room_id": "!r:x", "media_key": { "index": 300, "key": STANDARD.encode([1u8; KEY_LENGTH]) }, "member": { "claimed_device_id": "DEV" } }),
            json!({ "room_id": "!r:x", "media_key": { "index": 1, "key": STANDARD.encode([1u8; KEY_LENGTH]) } }),
            json!({ "room_id": "!r:x", "media_key": { "index": 1, "key": STANDARD.encode([1u8; KEY_LENGTH]) }, "member": { "claimed_device_id": "DEV" }, "member_id": 5 }),
        ] {
            assert_eq!(parse_key_content(&broken, "!r:x"), None, "{broken}");
        }
    }
}
