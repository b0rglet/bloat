//! Search the SDK-owned encrypted durable index with stable, demand-paged
//! snapshots. Initial catch-up is bounded and resumable; there is no history,
//! date, or total-result cap.
use super::{session::ChatSession, types::*};
use crate::ffi::StreamSink;
use matrix_sdk::{local_search::LocalSearchMessage, ruma::RoomId};
use std::{
    collections::HashMap,
    sync::{Arc, atomic::Ordering},
};
use tokio::sync::Semaphore;

#[cfg(test)]
use matrix_sdk::{
    deserialized_responses::{
        DecryptedRoomEvent, TimelineEvent, UnsignedDecryptionResult, UnsignedEventLocation,
    },
    local_search::current_body_and_source,
    ruma::{
        MilliSecondsSinceUnixEpoch,
        events::{
            relation::RelationType,
            room::message::{MessageType, RoomMessageEventContentWithoutRelation},
        },
    },
};
use serde_json::Value;
#[cfg(test)]
use std::time::Duration;
#[cfg(test)]
#[path = "search_replacement_tests.rs"]
mod replacement_tests;

const PAGE_SIZE: usize = 100;
fn failed() -> CoreError {
    CoreError::new(
        CoreErrorKind::Storage,
        "Could not search cached messages. Your local data has been preserved.",
        true,
    )
}
type Requests = std::sync::Mutex<HashMap<u32, Arc<Semaphore>>>;
pub(super) struct SearchRequest<'a> {
    requests: &'a Requests,
    pub id: u32,
    pub permit: Arc<Semaphore>,
}
impl<'a> SearchRequest<'a> {
    pub fn register(
        requests: &'a Requests,
        next: &std::sync::atomic::AtomicU32,
    ) -> Result<Self, CoreError> {
        let permit = Arc::new(Semaphore::new(0));
        let mut active = requests.lock().map_err(|_| failed())?;
        loop {
            let id = next.fetch_add(1, Ordering::Relaxed);
            if id != 0 && !active.contains_key(&id) {
                active.insert(id, permit.clone());
                return Ok(Self {
                    requests,
                    id,
                    permit,
                });
            }
        }
    }
    pub fn advance(requests: &Requests, id: u32) -> Result<(), CoreError> {
        let active = requests.lock().map_err(|_| failed())?;
        let request = active
            .get(&id)
            .ok_or_else(|| CoreError::invalid("This search has ended. Run the search again."))?;
        if request.available_permits() == 0 {
            request.add_permits(1);
        }
        Ok(())
    }
}
impl Drop for SearchRequest<'_> {
    fn drop(&mut self) {
        if let Ok(mut requests) = self.requests.lock() {
            requests.remove(&self.id);
        }
    }
}
impl ChatSession {
    fn set_search_status(&self, status: SearchIndexStatus) {
        self.search_status.send_if_modified(|current| {
            let changed = *current != status;
            *current = status;
            changed
        });
    }

    pub async fn watch_search_index(
        &self,
        sink: StreamSink<SearchIndexStatus>,
    ) -> Result<(), CoreError> {
        self.ensure_open()?;
        let mut status = self.search_status.subscribe();
        loop {
            let current = *status.borrow_and_update();
            tokio::select! {
                _ = self.stop.cancelled() => return Ok(()),
                result = sink.add(current) => if result.is_err() { return Ok(()); }
            }
            tokio::select! {
                _ = self.stop.cancelled() => return Ok(()),
                result = status.changed() => if result.is_err() { return Ok(()); }
            }
        }
    }

    pub(super) async fn maintain_search_index(&self) {
        use std::time::Duration;
        let Some(initial) = self.client.local_search_index() else {
            // Other SDK configurations can sync without a persistent search store.
            self.stop.cancelled().await;
            return;
        };
        let changes = initial.change_notifier();
        drop(initial);
        loop {
            // Refresh known rooms, including rooms joined since the last commit.
            let Some(index) = self.client.local_search_index() else {
                return;
            };
            let batch = index.catch_up_batch();
            tokio::pin!(batch);
            let progress = tokio::select! {
                result = &mut batch => result,
                _ = tokio::time::sleep(Duration::from_millis(500)) => {
                    self.set_search_status(SearchIndexStatus::Indexing);
                    batch.await
                }
            };
            let delay = match progress {
                Ok(progress) if progress.pending_events > 0 => {
                    self.set_search_status(SearchIndexStatus::Indexing);
                    Duration::from_millis(100)
                }
                Ok(_) => {
                    self.set_search_status(SearchIndexStatus::Ready);
                    // The occasional scan also covers external writes and rooms
                    // that became known after their events were persisted.
                    tokio::select! {
                        _ = self.stop.cancelled() => return,
                        _ = tokio::time::sleep(Duration::from_secs(30)) => continue,
                        _ = changes.notified() => {}
                    }
                    // Fixed from the first write, even under sustained traffic.
                    Duration::from_millis(150)
                }
                Err(_) => {
                    self.set_search_status(SearchIndexStatus::Retrying);
                    Duration::from_secs(5)
                }
            };
            tokio::select! {
                _ = self.stop.cancelled() => return,
                _ = tokio::time::sleep(delay) => {}
            }
        }
    }
    pub fn next_cached_search_page(&self, id: u32) -> Result<(), CoreError> {
        self.ensure_open()?;
        SearchRequest::advance(&self.search_requests, id)
    }
    pub async fn search_cached_messages(
        &self,
        query: String,
        room_id: Option<String>,
        oldest_first: bool,
        thread_root: Option<String>,
        sink: StreamSink<CachedSearchBatch>,
    ) -> Result<(), CoreError> {
        self.ensure_open()?;
        let query = query.trim();
        if !(2..=256).contains(&query.chars().count()) {
            return Err(CoreError::new(
                CoreErrorKind::InvalidInput,
                "Search needs between 2 and 256 characters.",
                false,
            ));
        }
        // Validate the user's input, before Unicode lowercase expansion.
        let query = query.to_lowercase();
        let scope = room_id
            .map(RoomId::parse)
            .transpose()
            .map_err(|_| CoreError::new(CoreErrorKind::InvalidInput, "Invalid room ID.", false))?;
        let rooms: Vec<_> = self
            .client
            .joined_rooms()
            .into_iter()
            .filter(|room| scope.as_deref().is_none_or(|id| id == room.room_id()))
            .map(|room| room.room_id().to_owned())
            .collect();
        if scope.is_some() && rooms.is_empty() {
            return Err(CoreError::new(
                CoreErrorKind::RoomUnavailable,
                "This room is not available.",
                false,
            ));
        }
        // Reject a malformed thread request before catch-up or a snapshot.
        let thread_root = match thread_root {
            Some(_) if scope.is_none() => {
                return Err(CoreError::new(
                    CoreErrorKind::InvalidInput,
                    "Thread search requires a room.",
                    false,
                ));
            }
            Some(root) => Some(matrix_sdk::ruma::EventId::parse(root).map_err(|_| {
                CoreError::new(CoreErrorKind::InvalidInput, "Invalid thread root.", false)
            })?),
            None => None,
        };
        let index = self.client.local_search_index().ok_or_else(failed)?;
        let request = SearchRequest::register(&self.search_requests, &self.next_search_id)?;
        let id = request.id;
        let mut revision = index.change_revision().await.map_err(|_| failed())?;
        let ignored = self.client.subscribe_to_ignore_user_list_changes();
        let initial_ignored = ignored.get();
        let index = index.excluding_senders(initial_ignored.clone());
        let indexed = loop {
            let progress = tokio::select! {_=self.stop.cancelled()=>return Ok(()),result=index.catch_up_batch()=>result.map_err(|_|failed())?};
            if progress.pending_events == 0 {
                let latest = index.change_revision().await.map_err(|_| failed())?;
                if revision == latest {
                    break progress.indexed_events;
                }
                revision = latest;
                continue;
            }
            if sink
                .add(CachedSearchBatch {
                    results: Vec::new(),
                    scanned_events: progress.indexed_events,
                    scanned_rooms: rooms.len() as u32,
                    complete: false,
                    limited: false,
                    search_id: id,
                    page: 0,
                    pending_events: progress.pending_events,
                    invalidated: false,
                })
                .await
                .is_err()
            {
                return Ok(());
            }
            tokio::task::yield_now().await;
        };
        let mut snapshot = index
            .snapshot(
                rooms.clone(),
                Some(query),
                if oldest_first {
                    matrix_sdk::local_search::SearchOrder::Oldest
                } else {
                    matrix_sdk::local_search::SearchOrder::Newest
                },
            )
            .await
            .map_err(|_| failed())?;
        if let Some(root) = thread_root {
            snapshot = snapshot.in_thread(root);
        }
        let mut page = 0;
        let mut names = HashMap::new();
        loop {
            let (returned, batch) = tokio::task::spawn_blocking(move || {
                let batch = snapshot.next_page(PAGE_SIZE);
                (snapshot, batch)
            })
            .await
            .map_err(|_| failed())?;
            snapshot = returned;
            let batch = batch.map_err(|_| failed())?;
            let mut results = Vec::with_capacity(batch.messages.len());
            for message in batch.messages {
                if let Some(result) = self.search_result(message, &mut names).await {
                    results.push(result);
                }
            }
            // A next-page request can race an edit/redaction. Never publish
            // old snapshot text merely because its permit beat the idle poll.
            if index.change_revision().await.map_err(|_| failed())? != revision
                || ignored.get() != initial_ignored
            {
                let _ = sink
                    .add(CachedSearchBatch {
                        results: Vec::new(),
                        scanned_events: indexed,
                        scanned_rooms: rooms.len() as u32,
                        complete: true,
                        limited: false,
                        search_id: id,
                        page,
                        pending_events: 0,
                        invalidated: true,
                    })
                    .await;
                return Ok(());
            }
            if sink
                .add(CachedSearchBatch {
                    results,
                    scanned_events: indexed,
                    scanned_rooms: rooms.len() as u32,
                    complete: true,
                    limited: batch.has_more,
                    search_id: id,
                    page,
                    pending_events: 0,
                    invalidated: false,
                })
                .await
                .is_err()
            {
                return Ok(());
            }
            loop {
                tokio::select! {
                    _=self.stop.cancelled()=>return Ok(()),
                    permit=request.permit.acquire(),if batch.has_more=>{permit.map_err(|_|failed())?.forget();break;}
                    _=tokio::time::sleep(std::time::Duration::from_millis(250))=>{
                        if index.change_revision().await.map_err(|_|failed())?!=revision || ignored.get()!=initial_ignored {
                            let _=sink.add(CachedSearchBatch {results:Vec::new(),scanned_events:indexed,scanned_rooms:rooms.len() as u32,complete:true,limited:false,search_id:id,page,pending_events:0,invalidated:true}).await;
                            return Ok(());
                        }
                    }
                }
            }

            page = page.checked_add(1).ok_or_else(failed)?;
        }
    }
    async fn search_result(
        &self,
        message: LocalSearchMessage,
        names: &mut HashMap<String, String>,
    ) -> Option<CachedSearchResult> {
        let room = self.client.get_room(&message.room_id)?;
        let id = message.event.event_id()?.to_string();
        let room_id = message.room_id.to_string();
        let room_name = if let Some(name) = names.get(&room_id) {
            name.clone()
        } else {
            let name = room
                .display_name()
                .await
                .map(|name| name.to_string())
                .unwrap_or_else(|_| room_id.clone());
            names.insert(room_id.clone(), name.clone());
            name
        };
        let authenticity = super::presentation::event_authenticity(&message.source, &room);
        Some(cached_result(message, id, room_name, authenticity))
    }
    #[cfg(test)]
    pub(super) async fn scan_cached_messages(
        &self,
        query: &str,
        scope: Option<&RoomId>,
    ) -> Result<CachedSearchBatch, CoreError> {
        let index = self.client.local_search_index().ok_or_else(failed)?;
        let progress = loop {
            let progress = index.catch_up_batch().await.map_err(|_| failed())?;
            if progress.pending_events == 0 {
                break progress;
            }
        };
        let rooms: Vec<_> = self
            .client
            .joined_rooms()
            .into_iter()
            .filter(|room| scope.is_none_or(|id| id == room.room_id()))
            .map(|room| room.room_id().to_owned())
            .collect();
        let mut snapshot = index
            .snapshot_newest(rooms.clone(), query.to_owned())
            .await
            .map_err(|_| failed())?;
        let mut output = CachedSearchBatch {
            results: Vec::new(),
            scanned_events: progress.indexed_events,
            scanned_rooms: rooms.len() as u32,
            complete: true,
            limited: false,
            search_id: 0,
            page: 0,
            pending_events: 0,
            invalidated: false,
        };
        let mut names = HashMap::new();
        loop {
            let page = snapshot.next_page(PAGE_SIZE).map_err(|_| failed())?;
            for message in page.messages {
                if let Some(result) = self.search_result(message, &mut names).await {
                    output.results.push(result);
                }
            }
            if !page.has_more {
                break;
            }
        }
        Ok(output)
    }
}
pub(super) fn cached_result(
    message: LocalSearchMessage,
    id: String,
    room_name: String,
    authenticity: Authenticity,
) -> CachedSearchResult {
    let concealed = message
        .source
        .raw()
        .get_field::<Value>("content")
        .ok()
        .flatten()
        .is_some_and(|c| {
            super::presentation::spoiler_content(c.get("m.new_content").unwrap_or(&c))
        });
    CachedSearchResult {
        order_key: message.order_key,
        // Edits point at their original event. Navigation uses the thread
        // relation on that original, even when the match came from an edit.
        thread_root: message.thread_root().map(|id| id.to_string()),
        authenticity,
        room_id: message.room_id.to_string(),
        room_name,
        event_id: id,
        sender_id: message
            .event
            .sender()
            .map(|sender| sender.to_string())
            .unwrap_or_default(),
        body: if concealed {
            "Spoiler".to_owned()
        } else {
            message.body
        },
        timestamp_ms: message
            .event
            .timestamp()
            .map(|time| u64::from(time.0).min(i64::MAX as u64) as i64)
            .unwrap_or(0),
    }
}
#[cfg(test)]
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
#[cfg(test)]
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
#[cfg(test)]
fn replacement_target(json: &Value) -> Option<&str> {
    let relation = json.get("content")?.get("m.relates_to")?;
    (relation.get("rel_type")?.as_str()? == "m.replace")
        .then(|| relation.get("event_id")?.as_str())
        .flatten()
}
#[cfg(test)]
pub(super) fn candidate(event: &TimelineEvent, query: &str, room_id: &RoomId) -> Option<String> {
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
#[cfg(test)]
fn current_body(
    original: &TimelineEvent,
    edits: &[TimelineEvent],
    room_id: &RoomId,
) -> Option<String> {
    current_body_and_source(original, edits, room_id).map(|(text, _)| text)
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
