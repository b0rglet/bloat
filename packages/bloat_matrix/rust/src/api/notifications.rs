use std::{
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
    time::{SystemTime, UNIX_EPOCH},
};

use matrix_sdk::{
    Client, RoomState,
    deserialized_responses::RawAnySyncOrStrippedTimelineEvent,
    ruma::{
        UserId,
        push::{Action, HighlightTweakValue, Tweak},
    },
};
use tokio::sync::broadcast;

use super::{session::ChatSession, types::*};
use crate::ffi::StreamSink;

fn notification_thread_root(event: &serde_json::Value) -> Option<String> {
    // Matrix keeps relationships in cleartext, including on m.room.encrypted.
    // Classify the conversation before decryption, as the SDK timeline does.
    if !matches!(
        event["type"].as_str()?,
        "m.room.message" | "m.room.encrypted"
    ) {
        return None;
    }
    let relation = &event["content"]["m.relates_to"];
    if relation["rel_type"].as_str()? != "m.thread" {
        return None;
    }
    matrix_sdk::ruma::EventId::parse(relation["event_id"].as_str()?)
        .ok()
        .map(|id| id.to_string())
}

pub(super) async fn install(
    client: &Client,
    sender: broadcast::Sender<IncomingNotification>,
    ready: Arc<AtomicBool>,
) {
    client
        .register_notification_handler(move |notification, room, client| {
            let sender = sender.clone();
            let ready = ready.clone();
            async move {
                if !ready.load(Ordering::SeqCst)
                    || room.state() != RoomState::Joined
                    || !notification
                        .actions
                        .iter()
                        .any(|action| matches!(action, Action::Notify))
                {
                    return;
                }
                let RawAnySyncOrStrippedTimelineEvent::Sync(raw) = notification.event else {
                    return;
                };
                let Ok(json) = serde_json::from_str::<serde_json::Value>(raw.json().get()) else {
                    return;
                };
                let Some(event_id) = json["event_id"].as_str() else {
                    return;
                };
                let Some(sender_id) = json["sender"].as_str() else {
                    return;
                };
                if client
                    .user_id()
                    .is_some_and(|own| own.as_str() == sender_id)
                {
                    return;
                }
                let timestamp = json["origin_server_ts"].as_i64().unwrap_or(0);
                let now = SystemTime::now()
                    .duration_since(UNIX_EPOCH)
                    .unwrap_or_default()
                    .as_millis() as i64;
                // Notifications from initial sync and old reconnect backlogs must not storm the desktop.
                if timestamp < now - 120_000 || timestamp > now + 60_000 {
                    return;
                }
                let kind = json["type"].as_str().unwrap_or("");
                if !matches!(kind, "m.room.message" | "m.room.encrypted")
                    || json["content"]["m.relates_to"]["rel_type"] == "m.replace"
                    || json["unsigned"].get("redacted_because").is_some()
                {
                    return;
                }
                let body = if kind == "m.room.message" {
                    json["content"]["body"]
                        .as_str()
                        .map(|body| body.chars().take(500).collect())
                } else {
                    None
                };
                let name = if let Ok(user) = UserId::parse(sender_id) {
                    super::presentation::sender_name(&room, &user).await
                } else {
                    return;
                };
                let room_name = room
                    .display_name()
                    .await
                    .map(|name| name.to_string())
                    .unwrap_or_else(|_| "Conversation".to_owned());
                let noisy = notification
                    .actions
                    .iter()
                    .any(|action| matches!(action, Action::SetTweak(Tweak::Sound(_))));
                let highlighted = notification.actions.iter().any(|action| {
                    matches!(
                        action,
                        Action::SetTweak(Tweak::Highlight(HighlightTweakValue::Yes))
                    )
                });
                // Notification callbacks contain raw events without encryption
                // metadata. Resolve the SDK cache, never infer verified status.
                let authenticity = if let Ok(id) = matrix_sdk::ruma::EventId::parse(event_id) {
                    if let Ok((cache, _owner)) = client.event_cache().room(room.room_id()).await {
                        cache
                            .find_event(&id)
                            .await
                            .ok()
                            .flatten()
                            .map(|event| super::presentation::event_authenticity(&event, &room))
                            .unwrap_or(Authenticity::Unknown)
                    } else {
                        Authenticity::Unknown
                    }
                } else {
                    Authenticity::Unknown
                };
                let authenticity = if authenticity == Authenticity::Unknown
                    && room.encryption_state().is_encrypted()
                {
                    // The callback may precede the cache update. An unresolved
                    // preview must not inherit a verified appearance.
                    Authenticity::AuthenticityNotGuaranteed
                } else {
                    authenticity
                };
                let _ = sender.send(IncomingNotification {
                    thread_root_id: notification_thread_root(&json),
                    authenticity,
                    room_id: room.room_id().to_string(),
                    event_id: event_id.to_owned(),
                    room_name,
                    sender_id: sender_id.to_owned(),
                    sender_name: name,
                    body,
                    timestamp_ms: timestamp,
                    noisy,
                    highlighted,
                });
            }
        })
        .await;
}

impl ChatSession {
    pub async fn watch_notifications(&self, sink: StreamSink<IncomingNotification>) {
        let mut receiver = self.notifications.subscribe();
        loop {
            tokio::select! {
                _ = self.stop.cancelled() => return,
                next = receiver.recv() => match next {
                    Ok(event) => if sink.add(event).await.is_err() { return; },
                    Err(broadcast::error::RecvError::Lagged(_)) => continue,
                    Err(broadcast::error::RecvError::Closed) => return,
                }
            }
        }
    }

    pub async fn mark_room_read(&self, room_id: String, event_id: String) -> Result<(), CoreError> {
        self.advance_read_state(room_id, event_id.clone(), Some(event_id), false)
            .await
            .map(|_| ())
    }
}

#[cfg(test)]
mod tests {
    use super::notification_thread_root;
    use serde_json::json;

    #[test]
    fn decrypted_thread_notification_names_its_validated_root() {
        let event = json!({"type":"m.room.message","content":{
            "body":"thread reply", "m.relates_to":{
                "rel_type":"m.thread", "event_id":"$thread:localhost",
                "m.in_reply_to":{"event_id":"$reply:localhost"}
            }
        }});
        assert_eq!(
            notification_thread_root(&event).as_deref(),
            Some("$thread:localhost")
        );
    }

    #[test]
    fn ordinary_replies_and_invalid_roots_do_not_claim_a_thread() {
        for kind in ["m.room.message", "m.room.encrypted"] {
            let main = json!({"type":kind,"content":{}});
            assert_eq!(notification_thread_root(&main), None);
            for relation in [
                json!(null),
                json!({"m.in_reply_to":{"event_id":"$reply:localhost"}}),
                json!({"rel_type":"m.replace", "event_id":"$original:localhost"}),
                json!({"rel_type":"m.reference", "event_id":"$other:localhost"}),
                json!({"rel_type":"m.thread", "event_id":"invalid"}),
                json!({"rel_type":"m.thread", "event_id":42}),
            ] {
                let event = json!({"type":kind,"content":{"m.relates_to":relation}});
                assert_eq!(notification_thread_root(&event), None);
            }
        }
    }

    #[test]
    fn encrypted_thread_notification_uses_cleartext_relation() {
        let event = json!({"type":"m.room.encrypted","content":{
            "m.relates_to":{
                "rel_type":"m.thread", "event_id":"$thread:localhost",
                "m.in_reply_to":{"event_id":"$reply:localhost"}
            }
        }});
        assert_eq!(
            notification_thread_root(&event).as_deref(),
            Some("$thread:localhost")
        );
    }

    #[test]
    fn unrelated_event_types_do_not_claim_notification_threads() {
        for kind in ["m.reaction", "m.room.member", ""] {
            let event = json!({"type":kind,"content":{
                "m.relates_to":{"rel_type":"m.thread", "event_id":"$thread:localhost"}
            }});
            assert_eq!(notification_thread_root(&event), None);
        }
    }
}
