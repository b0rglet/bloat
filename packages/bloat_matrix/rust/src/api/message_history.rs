//! A message's earlier versions, and what removed messages showed, kept on
//! this device while the user asks to see deleted messages.
use std::collections::HashMap;

use matrix_sdk::{
    Client, Room, check_validity_of_replacement_events,
    deserialized_responses::TimelineEvent,
    room::{IncludeRelations, RelationsOptions},
    ruma::{EventId, OwnedEventId, api::Direction, events::relation::RelationType, uint},
};
use serde_json::{Value, value::RawValue};

use super::{session::ChatSession, types::*};

/// Server pages of edits read for one history, 100 edits each.
const EDIT_PAGES: usize = 10;

/// The text `content` of a room message shows: its plain body and, when it
/// is formatted, its HTML.
pub(super) fn message_text(content: &Value) -> Option<(String, Option<String>)> {
    let body = content.get("body")?.as_str()?.to_owned();
    let formatted = (content.get("format").and_then(Value::as_str)
        == Some("org.matrix.custom.html"))
    .then(|| content.get("formatted_body").and_then(Value::as_str))
    .flatten()
    .map(str::to_owned);
    Some((body, formatted))
}

/// The original of `original`, then each of `edits` by its sender that
/// replaces it with new message content, by time. An edit the timeline would
/// not apply is left out, such as a cleartext one of an encrypted message.
pub(super) fn versions(
    original: &TimelineEvent,
    edits: impl IntoIterator<Item = TimelineEvent>,
) -> Vec<MessageVersion> {
    let parse =
        |event: &TimelineEvent| serde_json::from_str::<Value>(event.raw().json().get()).ok();
    let Some(original_json) = parse(original) else {
        return Vec::new();
    };
    let event_id = original_json["event_id"]
        .as_str()
        .unwrap_or_default()
        .to_owned();
    let sender = original_json["sender"].clone();
    let at = |event: &Value| event["origin_server_ts"].as_u64().unwrap_or_default();
    let mut versions = Vec::new();
    if original_json["type"] == "m.room.message"
        && let Some((body, formatted_body)) = message_text(&original_json["content"])
    {
        versions.push((
            (at(&original_json), String::new()),
            MessageVersion {
                body,
                formatted_body,
                timestamp_ms: at(&original_json),
            },
        ));
    }
    for edit in edits {
        if check_validity_of_replacement_events(
            original.raw(),
            original.encryption_info().map(AsRef::as_ref),
            edit.raw(),
            edit.encryption_info().map(AsRef::as_ref),
        )
        .is_err()
        {
            continue;
        }
        let Some(edit) = parse(&edit) else { continue };
        let relation = &edit["content"]["m.relates_to"];
        if edit["type"] != "m.room.message"
            || edit["sender"] != sender
            || relation["rel_type"] != "m.replace"
            || relation["event_id"].as_str() != Some(event_id.as_str())
        {
            continue;
        }
        let Some((body, formatted_body)) = message_text(&edit["content"]["m.new_content"]) else {
            continue;
        };
        let id = edit["event_id"].as_str().unwrap_or_default().to_owned();
        versions.push((
            (at(&edit), id),
            MessageVersion {
                body,
                formatted_body,
                timestamp_ms: at(&edit),
            },
        ));
    }
    // The original first, then edits by time, ties broken by event ID.
    versions.sort_by(|(a, _), (b, _)| a.cmp(b));
    if let Some(position) = versions.iter().position(|((_, id), _)| id.is_empty()) {
        let original = versions.remove(position);
        versions.insert(0, original);
    }
    versions.into_iter().map(|(_, version)| version).collect()
}

/// Shows what each removed message in `messages` showed, where this device
/// kept it while the user asked to see deleted messages.
pub(super) async fn attach_kept(client: &Client, room: &Room, messages: &mut [TimelineMessage]) {
    if !client.keeps_redacted_content() {
        return;
    }
    let Some(store) = client.local_thread_store() else {
        return;
    };
    let removed: Vec<OwnedEventId> = messages
        .iter()
        .filter(|message| matches!(message.kind, MessageKind::Redacted))
        .filter_map(|message| EventId::parse(message.event_id.as_deref()?).ok())
        .collect();
    if removed.is_empty() {
        return;
    }
    let Ok(kept) = store.kept_redacted_contents(room.room_id(), removed).await else {
        return;
    };
    let kept: HashMap<String, (String, Option<String>)> = kept
        .into_iter()
        .filter_map(|(id, content): (OwnedEventId, Box<RawValue>)| {
            let content = serde_json::from_str(content.get()).ok()?;
            Some((id.to_string(), message_text(&content)?))
        })
        .collect();
    for message in messages {
        if matches!(message.kind, MessageKind::Redacted)
            && let Some((body, formatted)) = message.event_id.as_deref().and_then(|id| kept.get(id))
        {
            message.deleted_body = Some(body.clone());
            message.deleted_formatted_body = formatted.clone();
        }
    }
}

impl ChatSession {
    /// Every version of `event_id` in `room_id`, oldest first. Edits come from
    /// the server, joined by those this device stored; without a connection
    /// the stored ones alone.
    pub async fn edit_history(
        &self,
        room_id: String,
        event_id: String,
    ) -> Result<Vec<MessageVersion>, CoreError> {
        self.ensure_open()?;
        let room = self.room(&room_id)?;
        let event_id = EventId::parse(&event_id).map_err(|_| {
            CoreError::new(CoreErrorKind::InvalidInput, "Invalid message ID.", false)
        })?;
        let original = room
            .load_or_fetch_event(&event_id, None)
            .await
            .map_err(|error| super::rooms::action_error("load this message", &error))?;
        let mut edits: HashMap<OwnedEventId, TimelineEvent> = HashMap::new();
        if let Ok((cache, _handles)) = room.event_cache().await
            && let Ok(Some((_, stored))) = cache
                .find_event_with_relations(&event_id, Some(vec![RelationType::Replacement]))
                .await
        {
            edits.extend(
                stored
                    .into_iter()
                    .filter_map(|edit| Some((edit.event_id()?.to_owned(), edit))),
            );
        }
        let mut options = RelationsOptions {
            include_relations: IncludeRelations::RelationsOfType(RelationType::Replacement),
            dir: Direction::Forward,
            limit: Some(uint!(100)),
            ..Default::default()
        };
        for page in 0..EDIT_PAGES {
            match room.relations(event_id.clone(), options.clone()).await {
                Ok(relations) => {
                    edits.extend(
                        relations
                            .chunk
                            .into_iter()
                            .filter_map(|edit| Some((edit.event_id()?.to_owned(), edit))),
                    );
                    match relations.next_batch_token {
                        Some(next) => options.from = Some(next),
                        None => break,
                    }
                }
                // Offline, the stored edits still show; with none stored, say so.
                Err(error) if page == 0 && edits.is_empty() => {
                    return Err(super::rooms::action_error(
                        "load this message's edits",
                        &error,
                    ));
                }
                Err(_) => break,
            }
        }
        Ok(versions(&original, edits.into_values()))
    }

    /// Keeps, from now on, what messages show when they are removed, and shows
    /// it with them. Turning it off stops that and erases everything kept.
    pub async fn set_keep_deleted_messages(&self, keep: bool) -> Result<(), CoreError> {
        self.ensure_open()?;
        self.client.set_keep_redacted_content(keep);
        if !keep && let Some(store) = self.client.local_thread_store() {
            store.forget_kept_redactions().await.map_err(|_| {
                CoreError::new(
                    CoreErrorKind::Storage,
                    "Could not erase the deleted messages kept on this device.",
                    true,
                )
            })?;
        }
        Ok(())
    }
}

#[cfg(test)]
#[path = "message_history_tests.rs"]
mod tests;
