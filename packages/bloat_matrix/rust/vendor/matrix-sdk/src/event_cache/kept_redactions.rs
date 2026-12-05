// Bloat: keep what a message showed when a redaction of it arrives, while the
// user asks for it. See `Client::set_keep_redacted_content`.
// SPDX-License-Identifier: Apache-2.0

use matrix_sdk_base::event_cache::Event;
use ruma::{EventId, MilliSecondsSinceUnixEpoch, OwnedUserId};
use serde::Deserialize;
use serde_json::value::RawValue;

use crate::Room;

/// The content `target` showed: the new content of its latest valid edit, or
/// its own. Only for a room message whose content was readable, so never for
/// ciphertext that could not be decrypted. An edit the timeline would not
/// apply, such as a cleartext one of an encrypted message, is passed over.
pub(super) fn shown_content(target: &Event, edits: &[Event]) -> Option<Box<RawValue>> {
    #[derive(Deserialize)]
    struct Edit {
        #[serde(rename = "m.new_content")]
        new_content: Box<RawValue>,
    }
    let message = |event: &Event| {
        event.raw().get_field::<String>("type").ok().flatten().as_deref() == Some("m.room.message")
    };
    if !message(target) {
        return None;
    }
    let raw = target.raw();
    let sender = raw.get_field::<OwnedUserId>("sender").ok().flatten()?;
    let content = raw.get_field::<Box<RawValue>>("content").ok().flatten()?;
    let latest = edits
        .iter()
        .filter(|edit| {
            message(edit)
                && edit.raw().get_field::<OwnedUserId>("sender").ok().flatten().as_ref()
                    == Some(&sender)
                && crate::check_validity_of_replacement_events(
                    target.raw(),
                    target.encryption_info().map(AsRef::as_ref),
                    edit.raw(),
                    edit.encryption_info().map(AsRef::as_ref),
                )
                .is_ok()
        })
        .filter_map(|edit| {
            let raw = edit.raw();
            // A redacted edit no longer has new content.
            let edit = raw.get_field::<Edit>("content").ok().flatten()?;
            let at = raw.get_field::<MilliSecondsSinceUnixEpoch>("origin_server_ts").ok().flatten()?;
            Some((at, edit.new_content))
        })
        .max_by_key(|(at, _)| *at);
    Some(latest.map_or(content, |(_, content)| content))
}

/// Whether `room`'s client keeps redacted content.
pub(super) fn keeping(room: &Room) -> bool {
    room.client().keeps_redacted_content()
}

/// Keeps `content` for the redacted `event`, unless keeping was turned off
/// meanwhile. A failure only loses the copy.
pub(super) async fn keep(room: &Room, event: &EventId, content: &RawValue) {
    #[cfg(feature = "sqlite")]
    if let Some(store) = room.client().inner.local_search_store.as_ref() {
        let client = room.client();
        if let Err(error) = store
            .keep_redacted_content(room.room_id(), event, content, move || {
                client.keeps_redacted_content()
            })
            .await
        {
            tracing::warn!("could not keep a redacted message: {error}");
        }
    }
    #[cfg(not(feature = "sqlite"))]
    let _ = (room, event, content);
}

#[cfg(test)]
mod tests {
    use matrix_sdk_test::event_factory::EventFactory;
    use ruma::{event_id, room_id, user_id};

    use matrix_sdk_base::event_cache::Event;

    use super::shown_content;

    #[test]
    fn test_shown_content_is_the_latest_edit_by_the_sender() {
        let f = EventFactory::new().room(room_id!("!r:e.org")).sender(user_id!("@a:e.org"));
        let original = f.text_msg("first").event_id(event_id!("$m")).into_event();
        let body = |content: Option<Box<serde_json::value::RawValue>>| {
            serde_json::from_str::<serde_json::Value>(content.unwrap().get()).unwrap()["body"]
                .as_str()
                .unwrap()
                .to_owned()
        };
        assert_eq!(body(shown_content(&original, &[])), "first");

        let edit = |text: &str, ts: u64, sender| {
            f.text_msg(format!("* {text}"))
                .sender(sender)
                .edit(event_id!("$m"), ruma::events::room::message::RoomMessageEventContent::text_plain(text).into())
                .server_ts(ts)
                .into_event()
        };
        let edits = [
            edit("second", 2, user_id!("@a:e.org")),
            edit("third", 3, user_id!("@a:e.org")),
            // Another sender cannot edit the message.
            edit("forged", 4, user_id!("@b:e.org")),
        ];
        assert_eq!(body(shown_content(&original, &edits)), "third");

        // A cleartext edit of an encrypted message is not one the timeline
        // shows, however late its timestamp.
        let encrypted = |event: Event| {
            Event::from_decrypted(
                matrix_sdk_base::deserialized_responses::DecryptedRoomEvent {
                    event: event.raw().clone().cast_unchecked(),
                    encryption_info: std::sync::Arc::new(
                        matrix_sdk_base::deserialized_responses::EncryptionInfo {
                            sender: user_id!("@a:e.org").to_owned(),
                            sender_device: None,
                            forwarder: None,
                            algorithm_info:
                                matrix_sdk_base::deserialized_responses::AlgorithmInfo::MegolmV1AesSha2 {
                                    curve25519_key: "fixture".into(),
                                    sender_claimed_keys: Default::default(),
                                    session_id: None,
                                },
                            verification_state:
                                matrix_sdk_base::deserialized_responses::VerificationState::Verified,
                        },
                    ),
                    unsigned_encryption_info: None,
                },
                None,
            )
        };
        let secret = encrypted(original.clone());
        let edits = [encrypted(edit("second", 2, user_id!("@a:e.org"))), edit("forged", 9, user_id!("@a:e.org"))];
        assert_eq!(body(shown_content(&secret, &edits)), "second");

        // Nothing is kept for events that are not readable messages.
        let reaction = f.reaction(event_id!("$m"), "👍").into_event();
        assert!(shown_content(&reaction, &[]).is_none());
    }
}
