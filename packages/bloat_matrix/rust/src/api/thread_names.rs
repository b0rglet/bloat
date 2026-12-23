//! Experimental MSC4558 metadata. The SDK owns transport, crypto and the queue.
use std::time::Duration;

use matrix_sdk::{
    Room, RoomState,
    deserialized_responses::RawAnySyncOrStrippedState,
    ruma::{
        EventId, Int, UserId,
        api::client::relations::get_relating_events_with_rel_type,
        events::{
            AnySyncTimelineEvent, StateEventType,
            room::power_levels::{RoomPowerLevels, SyncRoomPowerLevelsEvent},
        },
        serde::Raw,
    },
    send_queue::{LocalEcho, LocalEchoContent, RoomSendQueueUpdate, SendHandle},
};
use matrix_sdk_ui::timeline::{EventTimelineItem, MsgLikeKind};
use serde_json::{Value, json};

use super::{session::ChatSession, types::*};
use crate::ffi::StreamSink;

pub(super) const TYPE: &str = "moe.crafty.matrix.thread_name";

fn load_error() -> CoreError {
    CoreError::new(
        CoreErrorKind::Network,
        "Could not load the thread name. Try again when connected.",
        true,
    )
}

fn queue_error() -> CoreError {
    CoreError::new(
        CoreErrorKind::Storage,
        "Could not update the queued thread name. Try again.",
        true,
    )
}

pub(super) fn is_name_event(event: &Value) -> bool {
    event["type"] == TYPE
        || (event["type"] == "m.room.encrypted"
            && event["content"]["m.relates_to"]["rel_type"] == TYPE)
}

/// Whether a timeline item is a thread name, which titles its thread and is
/// never a message in the conversation. The send queue's copy has no raw JSON,
/// but keeps the event type. It is never replaced, because the SDK's default
/// filter drops the server's copy of a custom type. A name that cannot be
/// decrypted shows its relation in the clear.
pub(super) fn is_name_item(event: &EventTimelineItem) -> bool {
    event.content().as_msglike().is_some_and(|content| {
        matches!(&content.kind, MsgLikeKind::Other(other) if other.event_type().to_string() == TYPE)
    }) || event.latest_json().is_some_and(|raw| {
        serde_json::from_str::<Value>(raw.json().get()).is_ok_and(|value| is_name_event(&value))
    })
}

fn targets(content: &Value, root: &str) -> bool {
    content["m.relates_to"]["rel_type"] == TYPE && content["m.relates_to"]["event_id"] == root
}

fn normalized(value: &str) -> String {
    value.trim().chars().take(100).collect()
}

struct ThreadNamePermissions {
    levels: RoomPowerLevels,
    required: Int,
}

impl ThreadNamePermissions {
    fn permits(&self, sender: &str, author: &str) -> bool {
        UserId::parse(sender).is_ok_and(|user| {
            user.as_str() == author || self.levels.for_user(&user) >= self.required
        })
    }
}

async fn power_levels(room: &Room) -> Result<ThreadNamePermissions, CoreError> {
    // A new join can have the root event before its create event is synced.
    // Until then, only grant privileges established by the available state.
    let creators = room.creators().unwrap_or_default();
    let rules = room.clone_info().room_version_rules_or_default();
    let raw = room
        .get_state_event(StateEventType::RoomPowerLevels, "")
        .await
        .map_err(|_| load_error())?;
    let mut required = Int::from(50);
    let levels = match raw {
        Some(RawAnySyncOrStrippedState::Sync(raw)) => {
            if let Some(content) = raw
                .get_field::<Value>("content")
                .map_err(|_| load_error())?
                && let Some(value) = content[TYPE].as_i64()
            {
                required = Int::try_from(value).map_err(|_| load_error())?;
            }
            raw.deserialize_as_unchecked::<SyncRoomPowerLevelsEvent>()
                .map_err(|_| load_error())?
                .power_levels(&rules.authorization, creators)
        }
        None => RoomPowerLevels::new(Default::default(), &rules.authorization, creators),
        _ => return Err(load_error()),
    };
    Ok(ThreadNamePermissions { levels, required })
}

async fn root_event(room: &Room, root: &EventId, fresh: bool) -> Result<Value, CoreError> {
    // Fetch fresh bundles; a previously cached bundle may predate a rename or redaction.
    let event = if fresh {
        room.event(root, None).await
    } else {
        room.load_or_fetch_event(root, None).await
    }
    .map_err(|_| load_error())?;
    let value: Value = serde_json::from_str(event.raw().json().get()).map_err(|_| load_error())?;
    if value["event_id"].as_str() != Some(root.as_str())
        || value
            .get("room_id")
            .is_some_and(|id| id.as_str() != Some(room.room_id().as_str()))
        || value.get("state_key").is_some()
        || value["content"]["m.relates_to"].get("rel_type").is_some()
        || value["sender"]
            .as_str()
            .and_then(|s| UserId::parse(s).ok())
            .is_none()
    {
        return Err(CoreError::invalid(
            "This event cannot be named as a thread.",
        ));
    }
    Ok(value)
}

// Outer relationships are authoritative. The pinned SDK preserves an inner
// relationship when decrypting, so read only the name from the decrypted payload, never its relationship.
async fn read_name(room: &Room, envelope: &Value, root: &str) -> Result<Option<String>, CoreError> {
    if !targets(&envelope["content"], root) {
        return Err(load_error());
    }
    let value = if envelope["type"] == "m.room.encrypted" {
        let raw: Raw<AnySyncTimelineEvent> = Raw::new(envelope)
            .map_err(|_| load_error())?
            .cast_unchecked();
        let event = room
            .decrypt_event(raw.cast_ref_unchecked(), None)
            .await
            .map_err(|_| {
                CoreError::new(
                    CoreErrorKind::RoomUnavailable,
                    "The thread name cannot be decrypted yet. Retry after restoring keys.",
                    true,
                )
            })?;
        serde_json::from_str::<Value>(event.raw().json().get()).map_err(|_| load_error())?
    } else {
        if room
            .latest_encryption_state()
            .await
            .map_err(|_| load_error())?
            .is_encrypted()
        {
            return Err(load_error());
        }
        envelope.clone()
    };
    if value["type"] != TYPE {
        return Err(load_error());
    }
    let name = normalized(value["content"]["name"].as_str().unwrap_or_default());
    Ok((!name.is_empty()).then_some(name))
}

fn valid_envelope(value: &Value, room: &str, root: &str) -> bool {
    targets(&value["content"], root)
        && matches!(value["type"].as_str(), Some(TYPE | "m.room.encrypted"))
        && value.get("state_key").is_none()
        && value["unsigned"].get("redacted_because").is_none()
        && !value
            .get("room_id")
            .is_some_and(|id| id.as_str() != Some(room))
        && value["event_id"]
            .as_str()
            .and_then(|id| EventId::parse(id).ok())
            .is_some()
}

pub(super) async fn resolve(room: &Room, root: &EventId) -> Result<ThreadNameState, CoreError> {
    let original = root_event(room, root, true).await?;
    let levels = power_levels(room).await?;
    let author = original["sender"].as_str().ok_or_else(load_error)?;
    let can_rename =
        room.state() == RoomState::Joined && levels.permits(room.own_user_id().as_str(), author);
    let mut state = ThreadNameState {
        name: None,
        can_rename,
        pending_name: None,
        send_failed: false,
        error: None,
    };
    if let Some(bundle) = original["unsigned"]["m.relations"][TYPE].get("latest_event")
        && valid_envelope(bundle, room.room_id().as_str(), root.as_str())
    {
        // The MSC says a server bundle has already checked historical power levels.
        state.name = read_name(room, bundle, root.as_str()).await?;
        return Ok(state);
    }
    let mut from = None;
    // Include older eligible names while bounding network time and detecting cursor cycles.
    let deadline = tokio::time::Instant::now() + Duration::from_secs(20);
    let mut visited = std::collections::HashSet::new();
    loop {
        let mut request = get_relating_events_with_rel_type::v1::Request::new(
            room.room_id().to_owned(),
            root.to_owned(),
            TYPE.into(),
        );
        request.from = from.clone();
        request.limit = Some(100u8.into());
        let response = tokio::time::timeout_at(deadline, room.client().send(request).into_future())
            .await
            .map_err(|_| load_error())?
            .map_err(|_| load_error())?;
        for raw in &response.chunk {
            let Ok(value) = serde_json::from_str::<Value>(raw.json().get()) else {
                continue;
            };
            if !valid_envelope(&value, room.room_id().as_str(), root.as_str()) {
                continue;
            }
            let Some(sender) = value["sender"].as_str() else {
                continue;
            };
            if !levels.permits(sender, author) {
                continue;
            }
            state.name = read_name(room, &value, root.as_str()).await?;
            return Ok(state);
        }
        let Some(next) = response.next_batch else {
            return Ok(state);
        };
        if !visited.insert(next.clone()) || tokio::time::Instant::now() >= deadline {
            return Err(load_error());
        }
        from = Some(next);
    }
}

fn pending(echoes: &[LocalEcho], root: &str) -> Option<(String, bool, SendHandle, String)> {
    echoes.iter().rev().find_map(|echo| {
        let LocalEchoContent::Event {
            serialized_event,
            send_handle,
            send_error,
        } = &echo.content
        else {
            return None;
        };
        let (raw, kind) = serialized_event.raw();
        if kind != TYPE {
            return None;
        }
        let value: Value = serde_json::from_str(raw.json().get()).ok()?;
        targets(&value, root).then(|| {
            (
                normalized(value["name"].as_str().unwrap_or_default()),
                send_error.is_some(),
                send_handle.clone(),
                echo.transaction_id.to_string(),
            )
        })
    })
}

impl ChatSession {
    pub async fn watch_thread_name(
        &self,
        room_id: String,
        root: String,
        sink: StreamSink<ThreadNameState>,
    ) -> Result<(), CoreError> {
        self.ensure_open()?;
        let root =
            EventId::parse(root).map_err(|_| CoreError::invalid("Invalid thread identifier."))?;
        let room = self.room(&room_id)?;
        let mut updates = room.subscribe_to_updates();
        let queue = room.send_queue();
        let (_, mut sends) = queue.subscribe().await.map_err(|_| queue_error())?;
        let mut retry = tokio::time::interval(Duration::from_secs(30));
        retry.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
        retry.tick().await;
        let mut state = ThreadNameState {
            name: None,
            can_rename: false,
            pending_name: None,
            send_failed: false,
            error: None,
        };
        let mut refresh = true;
        loop {
            if refresh {
                state = match resolve(&room, &root).await {
                    Ok(value) => value,
                    Err(error) => ThreadNameState {
                        name: None,
                        can_rename: match (
                            root_event(&room, &root, false).await,
                            power_levels(&room).await,
                        ) {
                            (Ok(event), Ok(levels)) if room.state() == RoomState::Joined => {
                                event["sender"].as_str().is_some_and(|author| {
                                    levels.permits(room.own_user_id().as_str(), author)
                                })
                            }
                            _ => false,
                        },
                        pending_name: None,
                        send_failed: false,
                        error: Some(error.message),
                    },
                };
            }
            let (echoes, _) = queue.subscribe().await.map_err(|_| queue_error())?;
            let queued = pending(&echoes, root.as_str());
            state.pending_name = queued.as_ref().map(|(name, _, _, _)| name.clone());
            state.send_failed = queued
                .as_ref()
                .is_some_and(|(_, failed, _, _)| *failed || !queue.is_enabled());
            let transaction = queued
                .as_ref()
                .map(|(_, _, _, transaction)| transaction.as_str());
            refresh = true;
            if sink.add(state.clone()).await.is_err() {
                return Ok(());
            }
            loop {
                tokio::select! {
                    _ = self.stop.cancelled() => return Ok(()),
                    _ = retry.tick(), if state.error.is_some() => { break; },
                    update = sends.recv() => {
                        if matches!(update, Err(tokio::sync::broadcast::error::RecvError::Closed)) { return Ok(()); }
                        let relevant = match &update {
                            Ok(RoomSendQueueUpdate::NewLocalEvent(echo)) => pending(std::slice::from_ref(echo), root.as_str()).is_some(),
                            Ok(RoomSendQueueUpdate::SentEvent { transaction_id, .. }
                                | RoomSendQueueUpdate::SendError { transaction_id, .. }
                                | RoomSendQueueUpdate::CancelledLocalEvent { transaction_id }
                                | RoomSendQueueUpdate::RetryEvent { transaction_id }) => transaction == Some(transaction_id.as_str()),
                            Err(_) => true,
                            _ => false,
                        };
                        if relevant {
                            refresh = matches!(update, Ok(RoomSendQueueUpdate::SentEvent { .. }) | Err(_));
                            break;
                        }
                    },
                    update = updates.recv() => match update {
                        Ok(matrix_sdk::sync::RoomUpdate::Joined { updates, .. }) => {
                            // Sync gaps, power changes and redactions can invalidate a name.
                            let relevant = updates.timeline.limited || match &updates.state { matrix_sdk::sync::State::Before(events) | matrix_sdk::sync::State::After(events) => !events.is_empty() }
                                || updates.timeline.events.iter().any(|event| {
                                    serde_json::from_str::<Value>(event.raw().json().get()).is_ok_and(|value| {
                                        targets(&value["content"], root.as_str())
                                            || value["type"] == "m.room.redaction"
                                            || value["type"] == "m.room.power_levels"
                                    })
                                });
                            if relevant { break; }
                        },
                        Ok(_) | Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => { break; },
                        Err(tokio::sync::broadcast::error::RecvError::Closed) => return Ok(()),
                    },
                }
            }
        }
    }

    pub async fn set_thread_name(
        &self,
        room_id: String,
        root: String,
        name: String,
    ) -> Result<(), CoreError> {
        self.ensure_open()?;
        if name.trim().chars().count() > 100 {
            return Err(CoreError::invalid(
                "Thread names must be 100 characters or fewer.",
            ));
        }
        let root =
            EventId::parse(root).map_err(|_| CoreError::invalid("Invalid thread identifier."))?;
        let _guard = self.lock_room(&room_id).await?;
        let room = self.room(&room_id)?;
        let original = root_event(&room, &root, false).await?;
        let levels = power_levels(&room).await?;
        if !levels.permits(
            room.own_user_id().as_str(),
            original["sender"].as_str().ok_or_else(load_error)?,
        ) {
            return Err(CoreError::invalid(
                "Only the thread author or a permitted moderator can name this thread.",
            ));
        }
        let queue = room.send_queue();
        let (echoes, _) = queue.subscribe().await.map_err(|_| queue_error())?;
        if pending(&echoes, root.as_str()).is_some() {
            return Err(CoreError::invalid(
                "A thread name is already queued. Wait for it or cancel it first.",
            ));
        }
        let content = json!({"name": normalized(&name), "m.relates_to": {"rel_type": TYPE, "event_id": root.as_str()}});
        queue
            .send_raw(
                Raw::new(&content)
                    .map_err(|_| queue_error())?
                    .cast_unchecked(),
                TYPE.to_owned(),
            )
            .await
            .map_err(|_| queue_error())?;
        Ok(())
    }

    pub async fn update_thread_name_send(
        &self,
        room_id: String,
        root: String,
        retry: bool,
    ) -> Result<(), CoreError> {
        self.ensure_open()?;
        let _guard = self.lock_room(&room_id).await?;
        let room = self.room(&room_id)?;
        let queue = room.send_queue();
        let (echoes, _) = queue.subscribe().await.map_err(|_| queue_error())?;
        super::send_recovery::require_unblocked_queue(&echoes)?;
        let (_, _, handle, _) = pending(&echoes, &root)
            .ok_or_else(|| CoreError::invalid("This thread name is no longer queued."))?;
        if retry {
            check_root_permission(&room, &root).await?;
            handle.unwedge().await.map_err(|_| queue_error())?;
        } else {
            handle.abort().await.map_err(|_| queue_error())?;
        }
        self.resume_room_queue(&queue).await
    }
}

pub(super) async fn check_retry_permission(room: &Room, raw: &str) -> Result<(), CoreError> {
    let event: Value = serde_json::from_str(raw).map_err(|_| queue_error())?;
    let root = event["m.relates_to"]["event_id"]
        .as_str()
        .ok_or_else(queue_error)?;
    check_root_permission(room, root).await
}

async fn check_root_permission(room: &Room, root: &str) -> Result<(), CoreError> {
    let root =
        EventId::parse(root).map_err(|_| CoreError::invalid("Invalid thread identifier."))?;
    let original = root_event(room, &root, false).await?;
    if !power_levels(room).await?.permits(
        room.own_user_id().as_str(),
        original["sender"].as_str().ok_or_else(load_error)?,
    ) {
        return Err(CoreError::invalid(
            "You no longer have permission to name this thread.",
        ));
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn permissions_and_normalization() {
        use matrix_sdk::ruma::{
            events::room::power_levels::RoomPowerLevelsEventContent,
            room_version_rules::AuthorizationRules,
        };
        let content: RoomPowerLevelsEventContent =
            serde_json::from_value(json!({"users":{"@mod:x":60}})).unwrap();
        for (rules, owner_can_rename) in [
            (AuthorizationRules::V10, false),
            (AuthorizationRules::V12, true),
        ] {
            let policy = ThreadNamePermissions {
                levels: RoomPowerLevels::new(
                    content.clone().into(),
                    &rules,
                    [UserId::parse("@owner:x").unwrap()],
                ),
                required: Int::from(55),
            };
            assert!(policy.permits("@author:x", "@author:x"));
            assert!(policy.permits("@mod:x", "@author:x"));
            assert!(!policy.permits("@member:x", "@author:x"));
            assert!(!policy.permits("invalid", "invalid"));
            assert_eq!(policy.permits("@owner:x", "@author:x"), owner_can_rename);
        }
        assert_eq!(normalized("  Release  planning\n"), "Release  planning");
        assert_eq!(normalized(&"🧵".repeat(101)).chars().count(), 100);
        assert_eq!(normalized(" \n\t"), "");
    }

    #[test]
    fn relation_scope_redaction_and_metadata_classification() {
        let mut value = json!({"type": TYPE, "event_id": "$name", "content": {"name": "Plan", "m.relates_to": {"rel_type": TYPE, "event_id": "$root"}}});
        assert!(valid_envelope(&value, "!room:x", "$root"));
        assert!(is_name_event(&value));
        assert!(!valid_envelope(&value, "!room:x", "$other"));
        value["type"] = json!("m.room.encrypted");
        assert!(is_name_event(&value));
        value["type"] = json!("m.room.message");
        assert!(!is_name_event(&value));
        value["type"] = json!("m.room.encrypted");
        value["room_id"] = json!("!other:x");
        assert!(!valid_envelope(&value, "!room:x", "$root"));
        value["room_id"] = json!("!room:x");
        value["unsigned"] = json!({"redacted_because": {}});
        assert!(!valid_envelope(&value, "!room:x", "$root"));
    }
}
