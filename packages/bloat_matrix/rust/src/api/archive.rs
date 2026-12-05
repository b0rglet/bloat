//! Retained SDK history. No client, login, network, send queue or sync task.
use super::{
    client_setup::{validate_restore_account, validate_restore_store},
    presentation::cached_authenticity,
    search::{SearchRequest, cached_result},
    types::*,
};
use crate::ffi::StreamSink;
use matrix_sdk::{
    RoomInfo, SessionMeta, SqliteEventCacheStore, SqliteStateStore, StateStore,
    local_search::{LocalSearchIndex, LocalSearchMessage, current_body_and_source},
    ruma::{
        EventId, OwnedRoomId, RoomId, UserId,
        events::{GlobalAccountDataEventType, ignored_user_list::IgnoredUserListEventContent},
    },
};
use std::{
    collections::{HashMap, HashSet},
    path::Path,
    sync::{Arc, Mutex, atomic::AtomicU32},
};
use tokio::sync::Semaphore;
use zeroize::Zeroizing;

fn unavailable() -> CoreError {
    CoreError::new(
        CoreErrorKind::Storage,
        "Could not open this account’s archived history. Check its local files and store key.",
        true,
    )
}

pub struct HistoryArchive {
    pub(crate) stop: tokio_util::sync::CancellationToken,
    events: SqliteEventCacheStore,
    rooms: HashMap<OwnedRoomId, RoomInfo>,
    ignored: HashSet<String>,
    requests: Mutex<HashMap<u32, Arc<Semaphore>>>,
    next: AtomicU32,
}

impl HistoryArchive {
    pub async fn open(
        path: String,
        secret: String,
        user: String,
        device: String,
    ) -> Result<Self, CoreError> {
        let path = Path::new(&path);
        let secret = Zeroizing::new(secret);
        validate_restore_store(path).map_err(|_| unavailable())?;
        if !std::fs::symlink_metadata(path.join("matrix-sdk-event-cache.sqlite3"))
            .is_ok_and(|m| m.is_file() && m.len() > 0)
        {
            return Err(unavailable());
        }
        validate_restore_account(
            path,
            &secret,
            &SessionMeta {
                user_id: UserId::parse(user).map_err(|_| unavailable())?,
                device_id: device.into(),
            },
        )
        .await
        .map_err(|_| unavailable())?;
        let state = SqliteStateStore::open(path, Some(&secret))
            .await
            .map_err(|_| unavailable())?;
        let rooms = state
            .get_room_infos(&Default::default())
            .await
            .map_err(|_| unavailable())?
            .into_iter()
            .map(|info| (info.room_id().to_owned(), info))
            .collect();
        let ignored = match state
            .get_account_data_event(GlobalAccountDataEventType::IgnoredUserList)
            .await
            .map_err(|_| unavailable())?
        {
            Some(raw) => raw
                .get_field::<IgnoredUserListEventContent>("content")
                .map_err(|_| unavailable())?
                .ok_or_else(unavailable)?
                .ignored_users
                .into_keys()
                .map(|user| user.to_string())
                .collect(),
            None => HashSet::new(),
        };
        let events = SqliteEventCacheStore::open(path, Some(&secret))
            .await
            .map_err(|_| unavailable())?;
        // Archived history never shows what removed messages said; a store
        // archived before sign-out erased it loses it here.
        // Best effort: the history still opens, and it is tried each time.
        let _ = events.forget_kept_redactions().await;
        Ok(Self {
            stop: Default::default(),
            events,
            rooms,
            ignored,
            requests: Mutex::default(),
            next: AtomicU32::new(1),
        })
    }

    pub fn next_page(&self, id: u32) -> Result<(), CoreError> {
        SearchRequest::advance(&self.requests, id)
    }

    fn index(&self) -> LocalSearchIndex {
        self.events
            .local_search_index(self.rooms.keys().cloned().collect())
            .excluding_senders(self.ignored.iter().cloned().collect())
    }

    fn result(&self, message: LocalSearchMessage) -> Option<CachedSearchResult> {
        let info = self.rooms.get(&message.room_id)?;
        let sender = message.event.sender()?;
        if self.ignored.contains(sender.as_str()) {
            return None;
        }
        let id = message.event.event_id()?.to_string();
        let name = info
            .name()
            .map(str::to_owned)
            .unwrap_or_else(|| message.room_id.to_string());
        let authenticity =
            cached_authenticity(&message.source, info.encryption_state().is_encrypted());
        Some(cached_result(message, id, name, authenticity))
    }

    pub async fn search(
        &self,
        query: String,
        scope: Option<String>,
        oldest_first: bool,
        sink: StreamSink<CachedSearchBatch>,
    ) -> Result<(), CoreError> {
        let query = query.trim();
        if !(2..=256).contains(&query.chars().count()) {
            return Err(CoreError::invalid(
                "Search needs between 2 and 256 characters.",
            ));
        }
        let rooms: Vec<_> = match scope {
            Some(id) => vec![
                RoomId::parse(id)
                    .ok()
                    .filter(|id| self.rooms.contains_key(id))
                    .ok_or_else(unavailable)?,
            ],
            None => self.rooms.keys().cloned().collect(),
        };
        let index = self.index();
        let request = SearchRequest::register(&self.requests, &self.next)?;
        let mut batch = CachedSearchBatch {
            results: vec![],
            scanned_events: 0,
            scanned_rooms: rooms.len() as u32,
            complete: false,
            limited: false,
            search_id: request.id,
            page: 0,
            pending_events: 0,
            invalidated: false,
        };
        loop {
            let progress = index.catch_up_batch().await.map_err(|_| unavailable())?;
            batch.scanned_events = progress.indexed_events;
            batch.pending_events = progress.pending_events;
            if progress.pending_events == 0 {
                break;
            }
            if sink.add(batch.clone()).await.is_err() {
                return Ok(());
            }
        }
        let mut snapshot = index
            .snapshot(
                rooms,
                Some(query.to_lowercase()),
                if oldest_first {
                    matrix_sdk::local_search::SearchOrder::Oldest
                } else {
                    matrix_sdk::local_search::SearchOrder::Newest
                },
            )
            .await
            .map_err(|_| unavailable())?;
        loop {
            let (returned, page) = tokio::task::spawn_blocking(move || {
                let page = snapshot.next_page(100);
                (snapshot, page)
            })
            .await
            .map_err(|_| unavailable())?;
            snapshot = returned;
            let page = page.map_err(|_| unavailable())?;
            let result = CachedSearchBatch {
                results: page
                    .messages
                    .into_iter()
                    .filter_map(|m| self.result(m))
                    .collect(),
                complete: true,
                limited: page.has_more,
                ..batch.clone()
            };
            if sink.add(result).await.is_err() || !page.has_more {
                break;
            }
            request
                .permit
                .acquire()
                .await
                .map_err(|_| unavailable())?
                .forget();
            batch.page = batch.page.checked_add(1).ok_or_else(unavailable)?;
        }
        Ok(())
    }

    pub async fn context(
        &self,
        room: String,
        event: String,
        thread: Option<String>,
    ) -> Result<Vec<CachedSearchResult>, CoreError> {
        let missing = || CoreError::invalid("This message is unavailable in the archived history.");
        let room = RoomId::parse(room).map_err(|_| missing())?;
        let event = EventId::parse(event).map_err(|_| missing())?;
        if !self.rooms.contains_key(&room) {
            return Err(missing());
        }
        let context = self
            .events
            .local_event_context(&room, &event, 20, thread.as_deref() == Some(event.as_str()))
            .await
            .map_err(|_| unavailable())?
            .ok_or_else(missing)?;
        let messages: Vec<_> = context
            .events
            .into_iter()
            .filter_map(|original| {
                let (body, source) = current_body_and_source(&original, &[], &room)?;
                self.result(LocalSearchMessage {
                    room_id: room.clone(),
                    order_key: 0,
                    event: original,
                    body,
                    source,
                })
            })
            .filter(|m| m.thread_root == thread || thread.as_deref() == Some(&m.event_id))
            .collect();
        if !messages.iter().any(|m| m.event_id == event.as_str()) {
            return Err(missing());
        }
        Ok(messages)
    }
}
