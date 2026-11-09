//! Search reads the SDK's protected event cache in bounded chunks. No second
//! plaintext database or independent crypto/sync state is created.
use super::{session::ChatSession, types::*};
use crate::ffi::StreamSink;
use matrix_sdk::{
    check_validity_of_replacement_events,
    deserialized_responses::{
        DecryptedRoomEvent, TimelineEvent, UnsignedDecryptionResult, UnsignedEventLocation,
    },
    linked_chunk::{ChunkContent, LinkedChunkId},
    ruma::{
        EventId, MilliSecondsSinceUnixEpoch, RoomId,
        events::{
            relation::RelationType,
            room::message::{MessageType, RoomMessageEventContentWithoutRelation},
        },
    },
};
use serde_json::Value;
use std::{collections::HashSet, time::Duration};
#[cfg(test)]
#[path = "search_replacement_tests.rs"]
mod replacement_tests;

const EVENT_LIMIT: u32 = 100_000;
const RESULT_LIMIT: usize = 100;
fn failed() -> CoreError {
    CoreError::new(
        CoreErrorKind::Storage,
        "Could not search cached messages. Your local data has been preserved.",
        true,
    )
}
fn message(event: &TimelineEvent) -> Option<Value> {
    let json: Value = serde_json::from_str(event.raw().json().get()).ok()?;
    (json.get("type")?.as_str()? == "m.room.message"
        && json
            .get("unsigned")
            .and_then(|v| v.get("redacted_because"))
            .is_none())
    .then_some(json)
}
// Outer None is malformed content; inner None is a valid non-text message.
// Keep that distinction so an image edit removes old searchable text while a
// malformed edit is ignored just as it is by the SDK timeline.
fn content_text(content: &Value) -> Option<Option<String>> {
    let parsed: RoomMessageEventContentWithoutRelation =
        serde_json::from_value(content.clone()).ok()?;
    Some(match parsed.msgtype {
        MessageType::Text(value) => Some(value.body),
        MessageType::Notice(value) => Some(value.body),
        MessageType::Emote(value) => Some(value.body),
        _ => None,
    })
}
fn bundled_edit(original: &TimelineEvent, json: &Value, room_id: &RoomId) -> Option<TimelineEvent> {
    let value = json.get("unsigned")?.get("m.relations")?.get("m.replace")?;
    if value
        .get("room_id")
        .is_some_and(|value| value.as_str() != Some(room_id.as_str()))
    {
        return None;
    }
    let raw = matrix_sdk::ruma::serde::Raw::new(value).ok()?;
    match original
        .kind
        .unsigned_encryption_map()
        .and_then(|map| map.get(&UnsignedEventLocation::RelationsReplace))
    {
        Some(UnsignedDecryptionResult::Decrypted(info)) => Some(TimelineEvent::from_decrypted(
            DecryptedRoomEvent {
                event: raw.cast_unchecked(),
                encryption_info: info.clone(),
                unsigned_encryption_info: None,
            },
            None,
        )),
        Some(UnsignedDecryptionResult::UnableToDecrypt(_)) => None,
        None => Some(TimelineEvent::from_plaintext(raw.cast_unchecked())),
    }
}
fn is_redacted(event: &TimelineEvent) -> bool {
    let Ok(json) = serde_json::from_str::<Value>(event.raw().json().get()) else {
        return false;
    };
    json.get("unsigned")
        .and_then(|v| v.get("redacted_because"))
        .is_some()
        || json
            .get("content")
            .and_then(Value::as_object)
            .is_some_and(|content| content.is_empty())
}
fn replacement_target(json: &Value) -> Option<&str> {
    let relation = json.get("content")?.get("m.relates_to")?;
    (relation.get("rel_type")?.as_str()? == "m.replace")
        .then(|| relation.get("event_id")?.as_str())
        .flatten()
}
fn candidate(event: &TimelineEvent, query: &str, room_id: &RoomId) -> Option<String> {
    let json = message(event)?;
    let target = replacement_target(&json);
    let text = if target.is_some() {
        content_text(json.get("content")?.get("m.new_content")?)?
    } else {
        current_body(event, &[], room_id)
    }?;
    if !text.to_lowercase().contains(query) {
        return None;
    }
    Some(target.unwrap_or(event.event_id()?.as_str()).to_owned())
}
fn current_body(
    original: &TimelineEvent,
    edits: &[TimelineEvent],
    room_id: &RoomId,
) -> Option<String> {
    current_body_and_source(original, edits, room_id).map(|(text, _)| text)
}
fn current_body_and_source(
    original: &TimelineEvent,
    edits: &[TimelineEvent],
    room_id: &RoomId,
) -> Option<(String, TimelineEvent)> {
    let json = message(original)?;
    if replacement_target(&json).is_some() {
        return None;
    }
    let mut text = content_text(json.get("content")?)?;
    let mut source = original.clone();
    let mut selected_order = None;
    let bundled = bundled_edit(original, &json, room_id).filter(|bundle| {
        !edits
            .iter()
            .any(|edit| edit.event_id() == bundle.event_id() && is_redacted(edit))
    });
    for edit in bundled.iter().chain(edits.iter()) {
        let Some(json) = message(edit) else {
            continue;
        };
        if json
            .get("room_id")
            .is_some_and(|value| value.as_str() != Some(room_id.as_str()))
        {
            continue;
        }
        if check_validity_of_replacement_events(
            original.raw(),
            original.encryption_info().map(|v| v.as_ref()),
            edit.raw(),
            edit.encryption_info().map(|v| v.as_ref()),
        )
        .is_err()
        {
            continue;
        }
        let Some(updated) = json
            .get("content")
            .and_then(|value| value.get("m.new_content"))
            .and_then(content_text)
        else {
            continue;
        };
        // Matrix orders valid replacements by origin_server_ts, then event ID.
        // Use the raw protocol timestamp: the SDK's presentation timestamp can
        // be capped to receipt time or the containing thread root's timestamp.
        let Some(timestamp) = json.get("origin_server_ts").and_then(|value| {
            serde_json::from_value::<MilliSecondsSinceUnixEpoch>(value.clone()).ok()
        }) else {
            continue;
        };
        let Some(event_id) = edit.event_id() else {
            continue;
        };
        let order = (timestamp, event_id);
        if selected_order.is_some_and(|previous| order < previous) {
            continue;
        }
        // Equal IDs denote the same event. Prefer the direct cache copy's
        // current decryption/verification metadata over its bundled copy.
        text = updated;
        source = edit.clone();
        selected_order = Some(order);
    }
    text.map(|text| (text, source))
}
impl ChatSession {
    pub async fn search_cached_messages(
        &self,
        query: String,
        room_id: Option<String>,
        sink: StreamSink<CachedSearchBatch>,
    ) -> Result<(), CoreError> {
        self.ensure_open()?;
        let query = query.trim().to_lowercase();
        if !(2..=256).contains(&query.chars().count()) {
            return Err(CoreError::new(
                CoreErrorKind::InvalidInput,
                "Search needs between 2 and 256 characters.",
                false,
            ));
        }
        let scope = room_id
            .map(RoomId::parse)
            .transpose()
            .map_err(|_| CoreError::new(CoreErrorKind::InvalidInput, "Invalid room ID.", false))?;
        if scope
            .as_ref()
            .is_some_and(|id| self.client.get_room(id).is_none())
        {
            return Err(CoreError::new(
                CoreErrorKind::RoomUnavailable,
                "This room is not available.",
                false,
            ));
        }
        let mut updates = self
            .client
            .event_cache()
            .subscribe_to_room_generic_updates();
        loop {
            let result = self.scan_cached_messages(&query, scope.as_deref()).await?;
            if sink.add(result).await.is_err() {
                return Ok(());
            }
            loop {
                tokio::select! {
                    _=self.stop.cancelled()=>return Ok(()),
                    update=updates.recv()=>match update {
                        Ok(update) if scope.as_ref().is_none_or(|id|id==&update.room_id)=>break,
                        Err(tokio::sync::broadcast::error::RecvError::Closed)=>return Ok(()),
                        Err(tokio::sync::broadcast::error::RecvError::Lagged(_))=>break,
                        _=>{}
                    }
                }
            }
            tokio::select! {_=self.stop.cancelled()=>return Ok(()),_=tokio::time::sleep(Duration::from_millis(300))=>{}}
            while updates.try_recv().is_ok() {}
        }
    }
    pub(super) async fn scan_cached_messages(
        &self,
        query: &str,
        scope: Option<&RoomId>,
    ) -> Result<CachedSearchBatch, CoreError> {
        let mut output = CachedSearchBatch {
            results: Vec::new(),
            scanned_events: 0,
            scanned_rooms: 0,
            complete: true,
            limited: false,
        };
        let mut rooms = self.client.joined_rooms();
        rooms.sort_by(|a, b| a.room_id().cmp(b.room_id()));
        for room in rooms
            .into_iter()
            .filter(|room| scope.is_none_or(|id| id == room.room_id()))
        {
            if self.stop.is_cancelled() {
                return Err(failed());
            }
            let name = room
                .display_name()
                .await
                .map(|name| name.to_string())
                .unwrap_or_else(|_| room.room_id().to_string());
            output.scanned_rooms += 1;
            let mut before = None;
            let mut seen = HashSet::new();
            let mut visited_chunks = HashSet::new();
            loop {
                // Never hold the SDK's cross-process store lock across cache
                // lookups, UI delivery, or processing an entire room.
                let chunk = {
                    let lock = self
                        .client
                        .event_cache_store()
                        .lock()
                        .await
                        .map_err(|_| failed())?;
                    let store = lock.as_clean().ok_or_else(failed)?;
                    if let Some(id) = before {
                        store
                            .load_previous_chunk(LinkedChunkId::Room(room.room_id()), id)
                            .await
                            .map_err(|_| failed())?
                    } else {
                        store
                            .load_last_chunk(LinkedChunkId::Room(room.room_id()))
                            .await
                            .map_err(|_| failed())?
                            .0
                    }
                };
                let Some(chunk) = chunk else {
                    break;
                };
                if !visited_chunks.insert(chunk.identifier) {
                    return Err(failed());
                }
                if visited_chunks.len() > EVENT_LIMIT as usize {
                    output.limited = true;
                    break;
                }
                before = Some(chunk.identifier);
                let finished = chunk.previous.is_none();
                if let ChunkContent::Items(events) = chunk.content {
                    for event in events.into_iter().rev() {
                        if output.scanned_events >= EVENT_LIMIT {
                            output.limited = true;
                            break;
                        }
                        output.scanned_events += 1;
                        if let Some(id) = candidate(&event, query, room.room_id())
                            && seen.insert(id.clone())
                        {
                            let parsed = EventId::parse(id).map_err(|_| failed())?;
                            let (cache, _keep) = self
                                .client
                                .event_cache()
                                .room(room.room_id())
                                .await
                                .map_err(|_| failed())?;
                            if let Some((original, edits)) = cache
                                .find_event_with_relations(
                                    &parsed,
                                    Some(vec![RelationType::Replacement]),
                                )
                                .await
                                .map_err(|_| failed())?
                                && let Some((text, source)) =
                                    current_body_and_source(&original, &edits, room.room_id())
                                        .filter(|(text, _)| text.to_lowercase().contains(query))
                            {
                                output.results.push(CachedSearchResult {
                                    authenticity: super::presentation::event_authenticity(
                                        &source, &room,
                                    ),
                                    room_id: room.room_id().to_string(),
                                    room_name: name.clone(),
                                    event_id: parsed.to_string(),
                                    sender_id: original
                                        .sender()
                                        .map(|v| v.to_string())
                                        .unwrap_or_default(),
                                    body: text,
                                    timestamp_ms: original
                                        .timestamp()
                                        .map(|t| u64::from(t.0).min(i64::MAX as u64) as i64)
                                        .unwrap_or(0),
                                });
                                output.results.sort_by(|a, b| {
                                    b.timestamp_ms
                                        .cmp(&a.timestamp_ms)
                                        .then_with(|| a.event_id.cmp(&b.event_id))
                                });
                                if output.results.len() >= RESULT_LIMIT {
                                    // Broad queries must not perform tens of thousands
                                    // of relation lookups before displaying anything.
                                    output.limited = true;
                                    return Ok(output);
                                }
                            }
                        }
                        if output.scanned_events.is_multiple_of(32) {
                            tokio::task::yield_now().await;
                        }
                    }
                }
                if finished || output.scanned_events >= EVENT_LIMIT {
                    break;
                }
            }
            if output.scanned_events >= EVENT_LIMIT {
                output.limited = true;
                break;
            }
        }
        Ok(output)
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    fn room() -> &'static RoomId {
        matrix_sdk::ruma::room_id!("!room:test")
    }
    fn event(id: &str, sender: &str, content: Value) -> TimelineEvent {
        TimelineEvent::from_plaintext(matrix_sdk::ruma::serde::Raw::new(&serde_json::json!({"type":"m.room.message","event_id":id,"sender":sender,"origin_server_ts":1,"content":content})).unwrap().cast_unchecked())
    }
    #[test]
    fn edited_text_replaces_old_terms_and_spoofed_edits_are_ignored() {
        let root = event(
            "$root",
            "@a:test",
            serde_json::json!({"msgtype":"m.text","body":"old apricot"}),
        );
        let edit = event(
            "$edit",
            "@a:test",
            serde_json::json!({"msgtype":"m.text","body":"* new pear","m.new_content":{"msgtype":"m.text","body":"new pear"},"m.relates_to":{"rel_type":"m.replace","event_id":"$root"}}),
        );
        assert_eq!(
            current_body(&root, std::slice::from_ref(&edit), room()).as_deref(),
            Some("new pear")
        );
        let (body, source) =
            current_body_and_source(&root, std::slice::from_ref(&edit), room()).unwrap();
        assert_eq!(body, "new pear");
        assert_eq!(source.event_id(), edit.event_id());

        assert_eq!(candidate(&edit, "pear", room()).as_deref(), Some("$root"));
        let spoof = event(
            "$spoof",
            "@b:test",
            serde_json::json!({"msgtype":"m.text","body":"spoof","m.new_content":{"msgtype":"m.text","body":"spoof"},"m.relates_to":{"rel_type":"m.replace","event_id":"$root"}}),
        );
        assert_eq!(
            current_body(&root, &[spoof], room()).as_deref(),
            Some("old apricot")
        );
    }
    #[test]
    fn a_valid_edit_to_media_removes_the_old_text_from_search() {
        let root = event(
            "$root",
            "@a:test",
            serde_json::json!({"msgtype":"m.text","body":"old apricot"}),
        );
        let edit = event(
            "$edit",
            "@a:test",
            serde_json::json!({"msgtype":"m.text","body":"* picture","m.new_content":{"msgtype":"m.image","body":"picture","url":"mxc://test/image"},"m.relates_to":{"rel_type":"m.replace","event_id":"$root"}}),
        );
        assert!(current_body(&root, &[edit], room()).is_none());
    }
    #[test]
    fn bundled_replacements_supply_current_text_and_search_candidates() {
        let edit = event(
            "$edit",
            "@a:test",
            serde_json::json!({"msgtype":"m.text","body":"* new pear","m.new_content":{"msgtype":"m.text","body":"new pear"},"m.relates_to":{"rel_type":"m.replace","event_id":"$root"}}),
        );
        let mut json = serde_json::json!({"type":"m.room.message","event_id":"$root","sender":"@a:test","origin_server_ts":1,"content":{"msgtype":"m.text","body":"old apricot"}});
        json["unsigned"] = serde_json::json!({"m.relations":{"m.replace":serde_json::from_str::<Value>(edit.raw().json().get()).unwrap()}});
        let root = TimelineEvent::from_plaintext(
            matrix_sdk::ruma::serde::Raw::new(&json)
                .unwrap()
                .cast_unchecked(),
        );
        assert_eq!(
            current_body(&root, &[], room()).as_deref(),
            Some("new pear")
        );
        assert_eq!(candidate(&root, "pear", room()).as_deref(), Some("$root"));
        // A fresh redacted relation must override an older bundled copy,
        // including stores that retain only the empty redacted content.
        let redacted = event("$edit", "@a:test", serde_json::json!({}));
        assert_eq!(
            current_body(&root, &[redacted], room()).as_deref(),
            Some("old apricot")
        );
        json["unsigned"]["m.relations"]["m.replace"]["room_id"] = serde_json::json!("!other:test");
        let wrong_room = TimelineEvent::from_plaintext(
            matrix_sdk::ruma::serde::Raw::new(&json)
                .unwrap()
                .cast_unchecked(),
        );
        assert_eq!(
            current_body(&wrong_room, &[], room()).as_deref(),
            Some("old apricot")
        );
    }
    #[test]
    fn redacted_and_undecryptable_content_is_never_searchable() {
        let redacted = event("$redacted", "@a:test", serde_json::json!({}));
        assert!(candidate(&redacted, "apricot", room()).is_none());
        assert!(current_body(&redacted, &[], room()).is_none());
    }
}
