//! Explicit history preparation and complete, streaming local text export.
//! Persistence, pagination, decryption and relation ownership remain in the SDK.
use std::time::Duration;

use matrix_sdk::{RoomState, event_cache::EventCacheError};

use super::{session::ChatSession, types::*};
use crate::{ffi::StreamSink, wire::Wire};

pub struct HistoryProgress {
    pub pages: u32,
    pub events: u32,
    pub reached_start: bool,
    pub finished: bool,
}
impl Wire for HistoryProgress {
    fn write(&self, out: &mut Vec<u8>) {
        self.pages.write(out);
        self.events.write(out);
        self.reached_start.write(out);
        self.finished.write(out);
    }
}

pub struct HistoryMessage {
    pub event_id: String,
    pub sender_id: String,
    pub body: String,
    pub timestamp_ms: i64,
}
impl Wire for HistoryMessage {
    fn write(&self, out: &mut Vec<u8>) {
        self.event_id.write(out);
        self.sender_id.write(out);
        self.body.write(out);
        self.timestamp_ms.write(out);
    }
}

pub struct HistoryExportBatch {
    pub messages: Vec<HistoryMessage>,
    pub scanned_events: u32,
    pub finished: bool,
    pub limited: bool,
}
impl Wire for HistoryExportBatch {
    fn write(&self, out: &mut Vec<u8>) {
        self.messages.write(out);
        self.scanned_events.write(out);
        self.finished.write(out);
        self.limited.write(out);
    }
}

fn failed() -> CoreError {
    CoreError::new(
        CoreErrorKind::Storage,
        "Could not read the protected message cache. Your local data has been preserved.",
        true,
    )
}

fn pagination_error(error: EventCacheError) -> CoreError {
    if let EventCacheError::PaginationError(error) = &error {
        if super::session::session_token_is_invalid(error) {
            return CoreError::new(
                CoreErrorKind::SessionExpired,
                "Your session has expired. Sign in again to load history.",
                false,
            );
        }
        let retryable = matches!(error.as_ref(), matrix_sdk::Error::Timeout)
            || matches!(error.as_ref(), matrix_sdk::Error::Http(error) if super::errors::http_is_retryable(error));
        return CoreError::new(
            CoreErrorKind::Network,
            if retryable {
                "Could not load older history. Check your connection and try again."
            } else {
                "The server did not allow older history to be loaded. Check your membership and server access."
            },
            retryable,
        );
    }
    failed()
}

impl ChatSession {
    pub async fn load_history(
        &self,
        room_id: String,
        page_limit: u32,
        sink: StreamSink<HistoryProgress>,
    ) -> Result<(), CoreError> {
        self.ensure_open()?;
        if !(1..=50).contains(&page_limit) {
            return Err(CoreError::invalid(
                "Load between 1 and 50 history pages at a time.",
            ));
        }
        let room = self.room(&room_id)?;
        if room.state() != RoomState::Joined {
            return Err(CoreError::new(
                CoreErrorKind::RoomUnavailable,
                "Join this room before loading its history.",
                false,
            ));
        }
        let (cache, _keep) = self
            .client
            .event_cache()
            .room(room.room_id())
            .await
            .map_err(pagination_error)?;
        let pagination = cache.pagination();
        let mut events = 0u32;
        if sink
            .add(HistoryProgress {
                pages: 0,
                events,
                reached_start: false,
                finished: false,
            })
            .await
            .is_err()
        {
            return Ok(());
        }
        for page in 1..=page_limit {
            self.ensure_open()?;
            // Each iteration is bounded even for empty/repeating server pages.
            // The SDK may finish an already-shared request after cancellation;
            // this operation never schedules the following page after its sink closes.
            let outcome =
                tokio::time::timeout(Duration::from_secs(20), pagination.run_backwards_once(100))
                    .await
                    .map_err(|_| {
                        CoreError::new(
                            CoreErrorKind::Network,
                            "Loading history timed out. Cached messages have been kept; try again.",
                            true,
                        )
                    })?
                    .map_err(pagination_error)?;
            events = events.saturating_add(outcome.events.len().min(u32::MAX as usize) as u32);
            let finished = outcome.reached_start || page == page_limit;
            if sink
                .add(HistoryProgress {
                    pages: page,
                    events,
                    reached_start: outcome.reached_start,
                    finished,
                })
                .await
                .is_err()
                || finished
            {
                return Ok(());
            }
        }
        Ok(())
    }

    pub async fn export_cached_history(
        &self,
        room_id: String,
        sink: StreamSink<HistoryExportBatch>,
    ) -> Result<(), CoreError> {
        self.ensure_open()?;
        let room = self.room(&room_id)?;
        if room.state() != RoomState::Joined {
            return Err(CoreError::new(
                CoreErrorKind::RoomUnavailable,
                "Join this room before exporting its cached history.",
                false,
            ));
        }
        let index = self.client.local_search_index().ok_or_else(failed)?;
        let scanned = loop {
            self.ensure_open()?;
            let progress = index.catch_up_batch().await.map_err(|_| failed())?;
            let scanned = progress.indexed_events.min(u32::MAX as u64) as u32;
            if sink
                .add(HistoryExportBatch {
                    messages: Vec::new(),
                    scanned_events: scanned,
                    finished: false,
                    limited: false,
                })
                .await
                .is_err()
            {
                return Ok(());
            }
            if progress.pending_events == 0 {
                break scanned;
            }
        };
        // A fixed encrypted index reader preserves ordering and membership while
        // sync continues. Page size bounds memory and FFI writes, never history.
        let mut snapshot = index
            .snapshot_oldest(vec![room.room_id().to_owned()])
            .await
            .map_err(|_| failed())?;
        loop {
            self.ensure_open()?;
            let (next_snapshot, page) = tokio::task::spawn_blocking(move || {
                let page = snapshot.next_page(32);
                (snapshot, page)
            })
            .await
            .map_err(|_| failed())?;
            snapshot = next_snapshot;
            let page = page.map_err(|_| failed())?;
            let messages = page
                .messages
                .into_iter()
                .filter_map(|message| {
                    Some(HistoryMessage {
                        event_id: message.event.event_id()?.to_string(),
                        sender_id: message.event.sender()?.to_string(),
                        body: message.body,
                        timestamp_ms: message
                            .event
                            .timestamp()
                            .map(|time| u64::from(time.0).min(i64::MAX as u64) as i64)
                            .unwrap_or(0),
                    })
                })
                .collect();
            if sink
                .add(HistoryExportBatch {
                    messages,
                    scanned_events: scanned,
                    finished: !page.has_more,
                    limited: false,
                })
                .await
                .is_err()
                || !page.has_more
            {
                return Ok(());
            }
        }
    }
}
