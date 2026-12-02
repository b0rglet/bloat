use std::sync::{
    Arc,
    atomic::{AtomicBool, Ordering},
};

use matrix_sdk::{
    Client, RoomState,
    deserialized_responses::RawAnySyncOrStrippedTimelineEvent,
    ruma::{
        UserId,
        events::poll::unstable_start::UnstablePollStartEventContent,
        push::{Action, HighlightTweakValue, Tweak},
    },
};
use tokio::sync::broadcast;

use super::{session::ChatSession, types::*};
use crate::ffi::StreamSink;

#[cfg(test)]
#[test]
fn spoiler_fallback_text_is_concealed_in_notifications() {
    let event = serde_json::json!({"type":"m.room.message","content":{
        "msgtype":"m.text","body":"birthday","format":"org.matrix.custom.html",
        "formatted_body":"<span data-mx-spoiler>birthday</span>"}});
    assert_eq!(
        notification_preview(&event).unwrap().body.as_deref(),
        Some("Spoiler")
    );
}

#[cfg(test)]
#[test]
fn actions_read_as_the_sender_doing_them() {
    let event = serde_json::json!({"type":"m.room.message","content":{
        "msgtype":"m.emote","body":"slaps River around a bit with a large trout"}});
    let preview = notification_preview(&event).unwrap();
    assert_eq!(
        preview.text("Morgan").as_deref(),
        Some("* Morgan slaps River around a bit with a large trout")
    );
    let text = serde_json::json!({"type":"m.room.message","content":{
        "msgtype":"m.text","body":"waves"}});
    assert_eq!(
        notification_preview(&text)
            .unwrap()
            .text("Morgan")
            .as_deref(),
        Some("waves")
    );
}

struct NotificationPreview {
    body: Option<String>,
    thread_root_id: Option<String>,
    /// An action (`m.emote`), as written with /me.
    emote: bool,
}

impl NotificationPreview {
    /// The text to show, with an action's sender before it as IRC shows it.
    fn text(&self, sender: &str) -> Option<String> {
        let body = self.body.as_deref()?;
        Some(if self.emote {
            format!("* {sender} {body}")
        } else {
            body.to_owned()
        })
    }
}

fn notification_preview(event: &serde_json::Value) -> Option<NotificationPreview> {
    if super::thread_names::is_name_event(event)
        || event["content"]["m.relates_to"]["rel_type"] == "m.replace"
        || event["unsigned"].get("redacted_because").is_some()
    {
        return None;
    }
    let bounded_text = |text: &str| text.chars().take(500).collect();
    let body = match event["type"].as_str()? {
        "m.room.message" if super::presentation::spoiler_content(&event["content"]) => {
            Some("Spoiler".to_owned())
        }
        "m.room.message" => event["content"]["body"].as_str().map(bounded_text),
        "m.room.encrypted" => None,
        "org.matrix.msc3381.poll.start" => {
            // Admit the same new poll content as the SDK timeline.
            if event.get("state_key").is_some() {
                return None;
            }
            let UnstablePollStartEventContent::New(poll) =
                serde_json::from_value(event["content"].clone()).ok()?
            else {
                return None;
            };
            let text = if !poll.poll_start.question.text.trim().is_empty() {
                poll.poll_start.question.text.as_str()
            } else {
                poll.text
                    .as_deref()
                    .filter(|text| !text.trim().is_empty())
                    .unwrap_or("New poll")
            };
            Some(bounded_text(text))
        }
        _ => return None,
    };
    // Matrix keeps relationships in cleartext, including on m.room.encrypted.
    // Use the original event's relation, never a fallback reply or edit target.
    let relation = &event["content"]["m.relates_to"];
    let thread_root_id = if relation["rel_type"] == "m.thread" {
        relation["event_id"]
            .as_str()
            .and_then(|id| matrix_sdk::ruma::EventId::parse(id).ok())
            .map(|id| id.to_string())
    } else {
        None
    };
    Some(NotificationPreview {
        // A concealed action still says only "Spoiler".
        emote: event["content"]["msgtype"] == "m.emote"
            && !super::presentation::spoiler_content(&event["content"]),
        body,
        thread_root_id,
    })
}

pub struct RoomHighlight {
    id: String,
    sender: String,
    timestamp_ms: u64,
    thread_root: Option<String>,
}

impl crate::wire::Wire for RoomHighlight {
    fn write(&self, out: &mut Vec<u8>) {
        self.id.write(out);
        self.sender.write(out);
        self.timestamp_ms.write(out);
        self.thread_root.write(out);
    }
}

pub struct HighlightPage {
    events: Vec<RoomHighlight>,
    next: Option<String>,
}

impl crate::wire::Wire for HighlightPage {
    fn write(&self, out: &mut Vec<u8>) {
        self.events.write(out);
        self.next.write(out);
    }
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
                // Initial sync is gated above. Use the homeserver's age for
                // reconnect backlogs so local clock drift cannot silence new
                // messages; missing or negative server ages remain admissible.
                if json["unsigned"]["age"]
                    .as_i64()
                    .is_some_and(|age| age > 120_000)
                {
                    return;
                }
                let Some(preview) = notification_preview(&json) else {
                    return;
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
                let body = preview.text(&name);
                let _ = sender.send(IncomingNotification {
                    thread_root_id: preview.thread_root_id,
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
    pub async fn room_highlights(
        &self,
        room_id: String,
        cached: bool,
        from: Option<String>,
    ) -> Result<HighlightPage, CoreError> {
        self.ensure_open()?;
        let room = self.room(&room_id)?;
        let ignored = self
            .client
            .subscribe_to_ignore_user_list_changes()
            .get()
            .into_iter()
            .collect::<std::collections::HashSet<_>>();
        let project = |event: &matrix_sdk::deserialized_responses::TimelineEvent| {
            if !event
                .push_actions()?
                .iter()
                .any(|action| action.is_highlight())
            {
                return None;
            }
            let sender = event.sender()?;
            if sender == room.own_user_id() || ignored.contains(sender.as_str()) {
                return None;
            }
            let json = serde_json::from_str(event.raw().json().get()).ok()?;
            let preview = notification_preview(&json)?;
            Some(RoomHighlight {
                id: event.event_id()?.to_string(),
                sender: sender.to_string(),
                timestamp_ms: event.timestamp().map(|time| u64::from(time.0)).unwrap_or(0),
                thread_root: preview.thread_root_id,
            })
        };
        let cache_error = || {
            CoreError::new(
                CoreErrorKind::Storage,
                "Could not read cached mentions.",
                true,
            )
        };
        if cached {
            let (cache, _owner) = self
                .client
                .event_cache()
                .room(room.room_id())
                .await
                .map_err(|_| cache_error())?;
            let mut events = Vec::new();
            let mut scanned = 0;
            cache
                .rfind_map_event_in_memory_by(|event| {
                    if let Some(hit) = project(event) {
                        events.push(hit);
                    }
                    scanned += 1;
                    (events.len() >= 100 || scanned >= 2000).then_some(())
                })
                .await
                .map_err(|_| cache_error())?;
            return Ok(HighlightPage { events, next: None });
        }
        let mut options = matrix_sdk::room::MessagesOptions::backward().from(from.as_deref());
        options.limit = 100u32.into();
        let page = room
            .messages(options)
            .await
            .map_err(|err| super::rooms::action_error("search room history for mentions", &err))?;
        let events = page.chunk.iter().filter_map(project).collect();
        Ok(HighlightPage {
            events,
            next: page
                .end
                .filter(|end| !end.is_empty() && Some(end) != from.as_ref()),
        })
    }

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
    use super::notification_preview;
    use serde_json::json;

    fn notification_thread_root(event: &serde_json::Value) -> Option<String> {
        notification_preview(event).and_then(|preview| preview.thread_root_id)
    }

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

#[cfg(test)]
#[path = "notification_poll_tests.rs"]
mod poll_tests;

impl ChatSession {
    /// Registers an event-ID-only HTTP pusher, or removes it when `gateway` is
    /// absent. The app chooses the device name and the gateway-specific
    /// `default_payload` (a JSON object, such as an APNs alert); the account
    /// scope is always added to it as `bloat_account`.
    pub async fn configure_mobile_push(
        &self,
        app_id: String,
        pushkey: String,
        scope: String,
        gateway: Option<String>,
        device_name: String,
        payload: String,
    ) -> Result<(), CoreError> {
        use matrix_sdk::ruma::{
            api::client::push::{PusherIds, PusherInit, PusherKind},
            push::{HttpPusherData, PushFormat},
        };
        let invalid = || {
            CoreError::new(
                CoreErrorKind::InvalidInput,
                "Invalid push registration.",
                false,
            )
        };
        if app_id.is_empty()
            || app_id.len() > 64
            || pushkey.is_empty()
            || pushkey.len() > 512
            || scope.is_empty()
            || scope.len() > 128
            || device_name.trim().is_empty()
            || device_name.len() > 64
            || device_name.chars().any(char::is_control)
            || payload.len() > 2048
        {
            return Err(invalid());
        }
        let ids = PusherIds::new(pushkey, app_id);
        let pusher = self.client.pusher();
        let result = if let Some(endpoint) = gateway {
            let url = url::Url::parse(&endpoint).map_err(|_| invalid())?;
            // Plain HTTP only reaches a gateway on the homeserver's own
            // loopback interface, as in local test setups.
            let loopback = matches!(
                url.host(),
                Some(url::Host::Domain("localhost"))
                    | Some(url::Host::Ipv4(std::net::Ipv4Addr::LOCALHOST))
                    | Some(url::Host::Ipv6(std::net::Ipv6Addr::LOCALHOST))
            );
            if !(url.scheme() == "https" || url.scheme() == "http" && loopback)
                || url.host().is_none()
                || !url.username().is_empty()
                || url.password().is_some()
                || url.fragment().is_some()
                || url.query().is_some()
            {
                return Err(invalid());
            }
            let serde_json::Value::Object(mut default_payload) =
                serde_json::from_str(&payload).map_err(|_| invalid())?
            else {
                return Err(invalid());
            };
            default_payload.insert("bloat_account".into(), scope.into());
            let mut data = HttpPusherData::new(endpoint);
            data.format = Some(PushFormat::EventIdOnly);
            data.data
                .insert("default_payload".into(), default_payload.into());
            let registration = PusherInit {
                ids,
                kind: PusherKind::Http(data),
                app_display_name: "Bloat".into(),
                device_display_name: device_name,
                lang: "en".into(),
                profile_tag: None,
            };
            pusher.set(registration.into(), true).await
        } else {
            pusher.delete(ids).await
        };
        result.map_err(|_| {
            CoreError::new(
                CoreErrorKind::Network,
                "Could not update background notifications on the homeserver.",
                true,
            )
        })
    }
}

/// Bounds for ordering push alerts: the alerts of one room, the cached events
/// scanned per pass and the older pages loaded when some are missing.
const MAX_ALERT_EVENTS: usize = 100;
const MAX_SCANNED_EVENTS: usize = 5_000;
const ALERT_HISTORY_PAGES: usize = 2;

/// A thread reply, judged by its cleartext relation, which Matrix keeps on
/// `m.room.encrypted` events too. An event that cannot be read counts as one,
/// so its alert stays.
fn in_thread(event: &matrix_sdk::deserialized_responses::TimelineEvent) -> bool {
    serde_json::from_str::<serde_json::Value>(event.raw().json().get()).map_or(true, |json| {
        json["content"]["m.relates_to"]["rel_type"] == "m.thread"
    })
}

impl ChatSession {
    /// Of `events`, those that the room's cached timeline places at or before
    /// `read_through`, leaving out thread replies. Bloat withdraws their push
    /// alerts once the room is read through its latest event. The cache keeps
    /// sync order, so an event this device has not synced yet, which may be
    /// newer than `read_through`, is never returned. While some events are
    /// missing, up to two older pages are loaded: a sync after a long pause
    /// can skip the messages that were pushed. Nothing is returned when
    /// `read_through` itself is not cached.
    pub async fn main_events_read_through(
        &self,
        room_id: String,
        read_through: String,
        events: Vec<String>,
    ) -> Result<Vec<String>, CoreError> {
        use matrix_sdk::ruma::{EventId, OwnedEventId};
        use std::collections::HashSet;
        self.ensure_open()?;
        let invalid = || CoreError::new(CoreErrorKind::InvalidInput, "Invalid event IDs.", false);
        if events.len() > MAX_ALERT_EVENTS {
            return Err(invalid());
        }
        let through = EventId::parse(&read_through).map_err(|_| invalid())?;
        let mut pending = events
            .iter()
            .map(EventId::parse)
            .collect::<Result<HashSet<OwnedEventId>, _>>()
            .map_err(|_| invalid())?;
        let room = self.room(&room_id)?;
        let (cache, _owner) = self
            .client
            .event_cache()
            .room(room.room_id())
            .await
            .map_err(|_| {
                CoreError::new(
                    CoreErrorKind::Storage,
                    "Could not read cached messages.",
                    true,
                )
            })?;
        let mut read = Vec::new();
        for page in 0..=ALERT_HISTORY_PAGES {
            let mut reached = false;
            let mut scanned = 0;
            // Newest first: events seen before `read_through` are newer and
            // stay unread; the rest are at or before it.
            let scan = cache
                .rfind_map_event_in_memory_by(|event| {
                    scanned += 1;
                    if let Some(id) = event.event_id() {
                        reached |= id == through;
                        if pending.remove(id) && reached && !in_thread(event) {
                            read.push(id.to_string());
                        }
                    }
                    (pending.is_empty() || scanned >= MAX_SCANNED_EVENTS).then_some(())
                })
                .await;
            if scan.is_err() || !reached || pending.is_empty() || page == ALERT_HISTORY_PAGES {
                break;
            }
            // A failed or slow page keeps the alerts found so far; the rest
            // stay until a later read.
            match tokio::time::timeout(
                std::time::Duration::from_secs(20),
                cache.pagination().run_backwards_once(50),
            )
            .await
            {
                Ok(Ok(outcome)) if !outcome.reached_start || !outcome.events.is_empty() => {}
                _ => break,
            }
        }
        Ok(read)
    }
}
