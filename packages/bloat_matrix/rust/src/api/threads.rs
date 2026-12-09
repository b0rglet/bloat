use std::sync::Arc;

use matrix_sdk::{
    check_validity_of_replacement_events,
    deserialized_responses::{
        DecryptedRoomEvent, TimelineEvent, UnsignedDecryptionResult, UnsignedEventLocation,
    },
    ruma::{
        EventId, MilliSecondsSinceUnixEpoch,
        api::{client::receipt::create_receipt::v3::ReceiptType, error::ErrorKind},
        events::{
            AnySyncMessageLikeEvent, AnySyncTimelineEvent,
            room::message::{OriginalSyncRoomMessageEvent, Relation, SyncRoomMessageEvent},
        },
        serde::Raw,
    },
};
use matrix_sdk_ui::timeline::{
    RoomExt, Timeline, TimelineEventFocusThreadMode, TimelineFocus, TimelineItemContent,
    TimelineReadReceiptTracking,
};

use super::{session::ChatSession, types::*};
use crate::ffi::StreamSink;

#[cfg(test)]
#[path = "threads_tests.rs"]
mod tests;

fn directory_error(kind: Option<&ErrorKind>) -> CoreError {
    if matches!(kind, Some(ErrorKind::Unrecognized)) {
        CoreError::new(
            CoreErrorKind::RoomUnavailable,
            "This homeserver does not support the thread overview. Open a thread from its original message instead.",
            false,
        )
    } else {
        CoreError::new(
            CoreErrorKind::Network,
            "Could not load threads. Check your connection and try again.",
            true,
        )
    }
}

impl ChatSession {
    /// Server-paginated room threads, including roots outside the loaded chat.
    /// The SDK decrypts roots and bundled replies; Dart receives previews only.
    pub async fn list_threads(
        &self,
        room_id: String,
        from: Option<String>,
    ) -> Result<ThreadPage, CoreError> {
        self.ensure_open()?;
        if from.as_ref().is_some_and(|value| value.len() > 4096) {
            return Err(CoreError::invalid("Invalid thread page token."));
        }
        let room = self.room(&room_id)?;
        let response = room
            .list_threads(matrix_sdk::room::ListThreadsOptions {
                from,
                limit: Some(50u8.into()),
                ..Default::default()
            })
            .await
            .map_err(|error| directory_error(error.client_api_error_kind()))?;
        let mut items = Vec::new();
        for event in response.chunk.into_iter().take(50) {
            let count = event
                .thread_summary
                .summary()
                .map(|summary| summary.num_replies)
                .unwrap_or(0);
            let latest = event.bundled_latest_thread_event();
            if let Some(root) = thread_preview(&room, event).await {
                let latest = if let Some(event) = latest {
                    thread_preview(&room, event).await
                } else {
                    None
                };
                let read_counts = if let Ok(root_id) = EventId::parse(&root.event_id)
                    && let Ok((cache, _owner)) = self
                        .client
                        .event_cache()
                        .thread(room.room_id(), &root_id)
                        .await
                    && let Ok(receipts) = cache.read_receipts().await
                {
                    Some(ThreadReadCounts {
                        unread: receipts.num_unread,
                        mentions: receipts.num_mentions,
                    })
                } else {
                    None
                };
                items.push(ThreadSummary {
                    root,
                    latest,
                    reply_count: count,
                    read_counts,
                });
            }
        }
        self.ensure_open()?;
        Ok(ThreadPage {
            items,
            next_batch: response.prev_batch_token,
        })
    }

    pub async fn watch_thread(
        &self,
        room: String,
        subscription: u32,
        root: String,
        event: Option<String>,
        sink: StreamSink<TimelineUpdate>,
    ) -> Result<(), CoreError> {
        self.watch_timeline_focused(room, subscription, event, Some(root), sink)
            .await
    }

    pub(super) async fn open_thread_timeline(
        &self,
        room: &matrix_sdk::Room,
        root: &str,
        event: Option<&str>,
    ) -> Result<Arc<Timeline>, CoreError> {
        self.ensure_open()?;
        let root_id =
            EventId::parse(root).map_err(|_| CoreError::invalid("Invalid thread identifier."))?;
        // Thread and event contexts share the bounded context slot, but never
        // collide with each other or evict an SDK live-room timeline.
        let key = format!(
            "thread:{}",
            serde_json::to_string(&(root, event))
                .map_err(|_| CoreError::invalid("Invalid thread context."))?
        );
        if let Some(timeline) = self
            .recent_timelines
            .lock()
            .await
            .get(room.room_id().as_str(), Some(&key))
        {
            return Ok(timeline);
        }
        let focus = if let Some(target) = event {
            TimelineFocus::Event {
                target: EventId::parse(target)
                    .map_err(|_| CoreError::invalid("Invalid thread message identifier."))?,
                num_context_events: 30,
                thread_mode: TimelineEventFocusThreadMode::ForceThread,
            }
        } else {
            TimelineFocus::Thread {
                root_event_id: root_id,
            }
        };
        let timeline = room
            .timeline_builder()
            .with_internal_id_prefix(format!("{}:", matrix_sdk::ruma::TransactionId::new()))
            .with_focus(focus)
            .track_read_marker_and_receipts(TimelineReadReceiptTracking::AllEvents)
            .build()
            .await
            .map(Arc::new)
            .map_err(|_| {
                CoreError::new(
                    CoreErrorKind::RoomUnavailable,
                    "Could not open this thread. It may be unavailable or you may be offline.",
                    true,
                )
            })?;
        if let Some(target) = event
            && target != root
            && !timeline.items().await.iter().any(|item| {
                item.as_event().is_some_and(|event| {
                    event.event_id().is_some_and(|id| id.as_str() == target)
                        && event
                            .content()
                            .thread_root()
                            .is_some_and(|id| id.as_str() == root)
                })
            })
        {
            return Err(CoreError::invalid(
                "This message does not belong to the selected thread, or cannot be decrypted yet.",
            ));
        }
        let mut cache = self.recent_timelines.lock().await;
        self.ensure_open()?;
        if let Some(existing) = cache.get(room.room_id().as_str(), Some(&key)) {
            return Ok(existing);
        }
        cache.insert(room.room_id().as_str(), Some(&key), timeline.clone());
        Ok(timeline)
    }

    pub(super) async fn selected_thread(
        &self,
        room: &str,
        root: &str,
    ) -> Result<Arc<Timeline>, CoreError> {
        self.ensure_open()?;
        self.room(room)?;
        self.active_timeline
            .lock()
            .await
            .as_ref()
            .filter(|active| {
                active.timeline.room().room_id().as_str() == room
                    && active.thread_root.as_deref() == Some(root)
            })
            .map(|active| active.timeline.clone())
            .ok_or_else(|| CoreError::invalid("Open this thread before changing it."))
    }

    pub async fn send_thread_text(
        &self,
        room: String,
        root: String,
        body: String,
    ) -> Result<(), CoreError> {
        if body.trim().is_empty() || body.len() > 32000 {
            return Err(CoreError::invalid(
                "Messages must contain text and be smaller than 32 KB.",
            ));
        }
        let _guard = self.lock_room(&room).await?;
        let timeline = self.selected_thread(&room, &root).await?;
        // Timeline adds the thread relationship and retains durable SDK queue
        // ownership, including local echoes and retry/cancellation semantics.
        timeline
            .send(
                super::room_directory::composed_content(timeline.room(), body, true)
                    .await?
                    .into(),
            )
            .await
            .map_err(|_| {
                CoreError::new(
                    CoreErrorKind::Storage,
                    "Could not queue this thread reply. Your draft has been kept.",
                    true,
                )
            })?;
        Ok(())
    }

    pub async fn mark_thread_read(
        &self,
        room: String,
        root: String,
        event: String,
        public: bool,
    ) -> Result<(), CoreError> {
        self.ensure_open()?;
        let room = self.room(&room)?;
        let root =
            EventId::parse(root).map_err(|_| CoreError::invalid("Invalid thread identifier."))?;
        let event =
            EventId::parse(event).map_err(|_| CoreError::invalid("Invalid read position."))?;
        // The root belongs to the main timeline: a thread receipt on it reads no
        // reply, and Synapse refuses one until the thread has a reply.
        if event == root {
            return Err(CoreError::invalid(
                "A thread's first message is read in the room, not the thread.",
            ));
        }
        // A thread receipt must never set the room's fully-read marker.
        room.send_single_receipt(
            if public {
                ReceiptType::Read
            } else {
                ReceiptType::ReadPrivate
            },
            matrix_sdk::ruma::events::receipt::ReceiptThread::Thread(root),
            event,
        )
        .await
        .map_err(|error| super::errors::read_state_error(&error))?;
        Ok(())
    }
}

fn original_message(event: &TimelineEvent) -> Option<OriginalSyncRoomMessageEvent> {
    match event.raw().deserialize().ok()? {
        AnySyncTimelineEvent::MessageLike(AnySyncMessageLikeEvent::RoomMessage(
            SyncRoomMessageEvent::Original(message),
        )) => Some(message),
        _ => None,
    }
}

/// Resolve only the server's bundled replacement, using the SDK's decryption
/// and edit validation. A missing or invalid edit leaves the original intact.
async fn bundled_replacement(
    room: &matrix_sdk::Room,
    original: &TimelineEvent,
) -> Option<TimelineEvent> {
    let message = original_message(original)?;
    if matches!(message.content.relates_to, Some(Relation::Replacement(_))) {
        return None;
    }
    let json: serde_json::Value = serde_json::from_str(original.raw().json().get()).ok()?;
    let replacement = json.get("unsigned")?.get("m.relations")?.get("m.replace")?;
    // The SDK validator deliberately leaves room scoping to its caller.
    for value in [&json, replacement] {
        if value
            .get("room_id")
            .is_some_and(|id| id.as_str() != Some(room.room_id().as_str()))
        {
            return None;
        }
    }
    let raw: Raw<AnySyncTimelineEvent> = Raw::new(replacement).ok()?.cast_unchecked();
    let edit = match original
        .kind
        .unsigned_encryption_map()
        .and_then(|map| map.get(&UnsignedEventLocation::RelationsReplace))
    {
        Some(UnsignedDecryptionResult::Decrypted(info)) => TimelineEvent::from_decrypted(
            DecryptedRoomEvent {
                event: raw.cast_unchecked(),
                encryption_info: info.clone(),
                unsigned_encryption_info: None,
            },
            None,
        ),
        Some(UnsignedDecryptionResult::UnableToDecrypt(_)) => return None,
        None if replacement.get("type").and_then(serde_json::Value::as_str)
            == Some("m.room.encrypted") =>
        {
            // The SDK decrypts a bundled latest reply without recursively
            // decrypting its edit. Ask the SDK to decrypt that ciphertext too;
            // the edit must carry its own verification metadata.
            room.decrypt_event(raw.cast_ref_unchecked(), None)
                .await
                .ok()?
        }
        None => TimelineEvent::from_plaintext(raw),
    };
    // Typed parsing rejects redactions and malformed m.new_content. UTD edits
    // cannot be validated yet, so neither their envelope nor fallback is shown.
    let replacement = original_message(&edit)?;
    if !matches!(
        replacement.content.relates_to,
        Some(Relation::Replacement(_))
    ) {
        return None;
    }
    check_validity_of_replacement_events(
        original.raw(),
        original.encryption_info().map(AsRef::as_ref),
        edit.raw(),
        edit.encryption_info().map(AsRef::as_ref),
    )
    .ok()?;
    Some(edit)
}

pub(super) async fn thread_preview(
    room: &matrix_sdk::Room,
    event: TimelineEvent,
) -> Option<ThreadPreview> {
    let event_id = event.event_id()?.to_string();
    let sender = event.sender()?;
    // The SDK caps a bundled latest reply's time at its thread root's, which
    // dates every reply to the start of its thread. Read the event's own server
    // time instead, capped at now so a forged future time cannot sort first.
    let timestamp = event
        .raw()
        .get_field::<MilliSecondsSinceUnixEpoch>("origin_server_ts")
        .ok()
        .flatten()
        .map(|time| time.min(MilliSecondsSinceUnixEpoch::now()))
        .or_else(|| event.timestamp())?;
    let timestamp_ms = u64::from(timestamp.get()).min(i64::MAX as u64) as i64;
    let name = super::presentation::sender_name(room, &sender).await;
    let event = bundled_replacement(room, &event).await.unwrap_or(event);
    let authenticity = super::presentation::event_authenticity(&event, room);
    let (body, kind) = match TimelineItemContent::from_event(room, event).await {
        Some(content) => super::presentation::preview_body(&content)
            .unwrap_or_else(|| ("Message unavailable".to_owned(), MessageKind::Unsupported)),
        None => ("Message unavailable".to_owned(), MessageKind::Unsupported),
    };
    Some(ThreadPreview {
        authenticity,
        event_id,
        sender_id: sender.to_string(),
        sender_name: name,
        body: body.chars().take(500).collect(),
        timestamp_ms,
        kind,
    })
}
