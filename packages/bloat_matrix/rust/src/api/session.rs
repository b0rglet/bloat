use std::{
    collections::HashMap,
    path::Path,
    sync::{
        Arc,
        atomic::{AtomicBool, AtomicU32, Ordering},
    },
    time::Duration,
};

use futures_util::StreamExt;
use matrix_sdk::{
    Client, RoomState,
    config::{RequestConfig, SyncSettings},
    ruma::{RoomId, api::error::ErrorKind},
};
use matrix_sdk_ui::timeline::{
    EventSendState, MsgLikeKind, RoomExt, Timeline, TimelineDetails, TimelineEventFocusThreadMode,
    TimelineFocus, TimelineItem, TimelineItemContent, TimelineReadReceiptTracking,
};
use tokio::sync::{Mutex, Notify, broadcast};
use tokio_util::sync::CancellationToken;
use url::Url;
use zeroize::Zeroizing;

use super::runtime_value::RuntimeValue;
use super::timeline_cache::TimelineCache;
use super::types::*;
use crate::ffi::StreamSink;

#[cfg(test)]
use matrix_sdk::ruma::events::room::message::RoomMessageEventContent;

const MAX_VISIBLE_MESSAGES: usize = 500;

#[cfg(test)]
mod action_tests;
#[cfg(test)]
mod login_tests;
#[cfg(test)]
mod process_tests;
#[cfg(test)]
mod shutdown_tests;
#[cfg(test)]
mod timeline_cache_measurement;

pub struct ChatSession {
    pub(super) verification_inbox: Arc<super::verification_inbox::VerificationInbox>,
    pub(super) client: RuntimeValue<Client>,
    pub(crate) stop: CancellationToken,
    pub(super) notifications: broadcast::Sender<IncomingNotification>,
    pub(super) notifications_ready: Arc<AtomicBool>,
    pub(super) view_only: bool,
    view_slots: Arc<AtomicU32>,
    view_released: AtomicBool,
    sync_running: AtomicBool,
    timeline_generation: AtomicU32,
    pub(super) active_timeline: Mutex<Option<ActiveTimeline>>,
    pub(super) recent_timelines: Mutex<TimelineCache<Arc<Timeline>>>,
    pub(super) room_changes: Arc<Notify>,
    pub(super) action_revision: Arc<AtomicU32>,
    pub(super) read_updates: Arc<Mutex<()>>,
    queue_lifecycle: Arc<Mutex<()>>,
    shutdown_refresh: Mutex<Option<matrix_sdk::authentication::SessionRefreshGuard>>,
    pub(super) dm_creations: Arc<Mutex<HashMap<String, matrix_sdk::ruma::OwnedRoomId>>>,
    pub(super) room_locks: Arc<Mutex<HashMap<String, Arc<Mutex<()>>>>>,
}

pub(super) struct ActiveTimeline {
    subscription_id: u32,
    pub(super) timeline: Arc<Timeline>,
    pub(super) thread_root: Option<String>,
    cancel: CancellationToken,
}

pub(super) fn session_token_is_invalid(error: &matrix_sdk::Error) -> bool {
    fn invalid_http(error: &matrix_sdk::HttpError) -> bool {
        use matrix_sdk::authentication::oauth::error::{
            BasicErrorResponseType, OAuthError, RequestTokenError,
        };

        match error {
            matrix_sdk::HttpError::Cached(inner)
            | matrix_sdk::HttpError::RefreshToken(matrix_sdk::RefreshTokenError::MatrixAuth(
                inner,
            )) => invalid_http(inner),
            matrix_sdk::HttpError::RefreshToken(matrix_sdk::RefreshTokenError::OAuth(inner)) => {
                matches!(inner.as_ref(),
                    OAuthError::RefreshToken(RequestTokenError::ServerResponse(response))
                    if *response.error() == BasicErrorResponseType::InvalidGrant)
            }
            _ => matches!(
                error.client_api_error_kind(),
                Some(ErrorKind::UnknownToken { .. })
            ),
        }
    }

    // Automatic refresh wraps a rejected refresh token instead of returning
    // the original access-token error. Only definite rejection of the session's
    // credentials is terminal; failed transport, denied requests and malformed
    // replies still require retrying without deleting the saved account.
    matches!(error, matrix_sdk::Error::Http(error) if invalid_http(error))
}

impl ChatSession {
    pub async fn login(
        homeserver: String,
        username: String,
        password: String,
        data_path: String,
        store_secret: String,
    ) -> Result<Self, CoreError> {
        let password = Zeroizing::new(password);
        let store_secret = Zeroizing::new(store_secret);
        if username.trim().is_empty() || password.is_empty() {
            return Err(CoreError::new(
                CoreErrorKind::InvalidInput,
                "Enter your username and password.",
                false,
            ));
        }
        let client = build_client(&homeserver, &data_path, &store_secret, true).await?;
        client
            .matrix_auth()
            .login_username(username.trim(), &password)
            .initial_device_display_name("Bloat desktop")
            .request_refresh_token()
            .send()
            .await
            .map_err(|error| super::errors::password_login_error(&error))?;
        Self::from_client(client).await
    }

    pub async fn restore(
        homeserver: String,
        session_json: String,
        data_path: String,
        store_secret: String,
    ) -> Result<Self, CoreError> {
        let session_json = Zeroizing::new(session_json);
        let store_secret = Zeroizing::new(store_secret);
        let session = super::auth::decode_session(&session_json)?;
        validate_restore_store(Path::new(&data_path))?;
        validate_restore_account(Path::new(&data_path), &store_secret, session.meta()).await?;
        let client = build_client(&homeserver, &data_path, &store_secret, false).await?;
        client.restore_session(session).await
            .map_err(|_| CoreError::new(CoreErrorKind::Storage, "Could not restore the saved device and encryption store. Your local data has been preserved.", false))?;
        Self::from_client(client).await
    }

    pub async fn session_record(&self) -> Result<SessionRecord, CoreError> {
        super::auth::record(&self.client)
    }

    pub async fn watch_session_records(
        &self,
        sink: StreamSink<SessionRecord>,
    ) -> Result<(), CoreError> {
        let mut changes = self.client.subscribe_to_session_changes();
        loop {
            if sink.add(self.session_record().await?).await.is_err() {
                return Ok(());
            }
            tokio::select! {
                _ = self.stop.cancelled() => return Ok(()),
                result = changes.recv() => { if matches!(result, Err(broadcast::error::RecvError::Closed)) { return Ok(()); } }
            }
        }
    }

    /// A single owner drives classic sync. The UI sees cached rooms immediately.
    pub async fn watch_rooms(&self, sink: StreamSink<RoomUpdate>) -> Result<(), CoreError> {
        self.sync_rooms(|update| {
            let sink = &sink;
            async move { sink.add(update).await.is_ok() }
        })
        .await
    }

    // The bridge and process integration tests exercise the same sync owner.
    async fn sync_rooms<F: std::future::Future<Output = bool>>(
        &self,
        mut publish: impl FnMut(RoomUpdate) -> F,
    ) -> Result<(), CoreError> {
        self.ensure_open()?;
        if self.view_only || self.sync_running.swap(true, Ordering::SeqCst) {
            return Err(CoreError::new(
                CoreErrorKind::InvalidInput,
                "A sync subscription is already active.",
                false,
            ));
        }
        struct Owner<'a>(&'a AtomicBool);
        impl Drop for Owner<'_> {
            fn drop(&mut self) {
                self.0.store(false, Ordering::SeqCst);
            }
        }
        let _owner = Owner(&self.sync_running);
        let mut sequence = 0;
        let mut room_info = self.client.room_info_notable_update_receiver();
        let mut info_open = true;
        let mut retry_seconds = 1;
        let mut status = SyncStatus::Connecting;
        self.client
            .send_queue()
            .respawn_tasks_for_rooms_with_unsent_requests()
            .await;
        'sync: loop {
            if !publish(self.room_update(sequence, status.clone()).await).await {
                break;
            }
            sequence += 1;
            if status == SyncStatus::SessionExpired {
                break;
            }
            let sync = self
                .client
                .sync_once(SyncSettings::default().timeout(Duration::from_secs(25)));
            tokio::pin!(sync);
            let metadata_refresh = tokio::time::sleep(Duration::from_millis(50));
            tokio::pin!(metadata_refresh);
            let mut metadata_dirty = false;
            // Keep the in-flight sync alive while publishing local SDK membership
            // changes, so accepting/leaving doesn't wait for the long poll.
            let result = loop {
                tokio::select! {
                    _ = self.stop.cancelled() => break 'sync,
                    result = &mut sync => break result,
                    update = room_info.recv(), if info_open => {
                        if matches!(update, Err(broadcast::error::RecvError::Closed)) { info_open = false; continue; }
                        if !metadata_dirty {
                            metadata_refresh.as_mut().reset(tokio::time::Instant::now() + Duration::from_millis(50));
                        }
                        metadata_dirty = true;
                    }
                    _ = &mut metadata_refresh, if metadata_dirty => {
                        metadata_dirty = false;
                        while room_info.try_recv().is_ok() {}
                        if !publish(self.room_update(sequence, status.clone()).await).await { break 'sync; }
                        sequence += 1;
                    }
                    _ = self.room_changes.notified() => {
                        if !publish(self.room_update(sequence, status.clone()).await).await { break 'sync; }
                        sequence += 1;
                    }
                }
            };
            match result {
                Ok(_) => {
                    self.notifications_ready.store(true, Ordering::SeqCst);
                    if status == SyncStatus::Reconnecting && !self.resume_queue().await {
                        break;
                    }
                    status = SyncStatus::Online;
                    retry_seconds = 1;
                }
                Err(error) if session_token_is_invalid(&error) => {
                    status = SyncStatus::SessionExpired;
                }
                Err(_) => {
                    status = SyncStatus::Reconnecting;
                    // Publish the offline state before backing off.
                    if !publish(self.room_update(sequence, status.clone()).await).await {
                        break;
                    }
                    sequence += 1;
                    tokio::select! {
                        _ = self.stop.cancelled() => break,
                        _ = self.room_changes.notified() => {},
                        _ = tokio::time::sleep(Duration::from_secs(retry_seconds)) => {}
                    }
                    retry_seconds = (retry_seconds * 2).min(30);
                }
            }
        }
        Ok(())
    }

    pub async fn watch_timeline(
        &self,
        room_id: String,
        subscription_id: u32,
        event_id: Option<String>,
        sink: StreamSink<TimelineUpdate>,
    ) -> Result<(), CoreError> {
        self.watch_timeline_focused(room_id, subscription_id, event_id, None, sink)
            .await
    }

    pub(super) async fn watch_timeline_focused(
        &self,
        room_id: String,
        subscription_id: u32,
        event_id: Option<String>,
        thread_root: Option<String>,
        sink: StreamSink<TimelineUpdate>,
    ) -> Result<(), CoreError> {
        self.ensure_open()?;
        // Opt-in local diagnostics contain durations/counts only, never room IDs,
        // event IDs, message bodies, credentials, or SDK debug representations.
        let trace = (std::env::var("BLOAT_TIMELINE_TRACE").as_deref() == Ok("1"))
            .then(std::time::Instant::now);
        self.timeline_generation
            .fetch_max(subscription_id, Ordering::SeqCst);
        let room = self.room(&room_id)?;
        let opened = if let Some(root) = thread_root.as_deref() {
            self.open_thread_timeline(&room, root, event_id.as_deref())
                .await
        } else {
            self.open_timeline(&room, event_id.as_deref(), Some(subscription_id))
                .await
        };
        // A stale request must not promote an old room in the recent cache.
        if self.timeline_generation.load(Ordering::SeqCst) != subscription_id {
            return Ok(());
        }
        let timeline = opened?;
        let opened_us = trace.map(|start| start.elapsed().as_micros());
        let cancel = self.stop.child_token();
        {
            let mut active = self.active_timeline.lock().await;
            if self.stop.is_cancelled()
                || self.timeline_generation.load(Ordering::SeqCst) != subscription_id
            {
                return Ok(());
            }
            if let Some(previous) = active.take() {
                previous.cancel.cancel();
            }
            *active = Some(ActiveTimeline {
                thread_root,
                subscription_id,
                timeline: timeline.clone(),
                cancel: cancel.clone(),
            });
        }
        let (mut items, updates) = timeline.subscribe().await;
        let own_receipts = timeline.subscribe_own_user_read_receipts_changed().await;
        let snapshot_us = trace.map(|start| start.elapsed().as_micros());
        futures_util::pin_mut!(own_receipts);
        futures_util::pin_mut!(updates);
        let initial_anchor = super::read_state::initial_anchor(&room).await?;
        let anchor_us = trace.map(|start| start.elapsed().as_micros());
        let mut sequence = 0;
        loop {
            let mut messages =
                map_window_for_user(items.iter().map(Arc::as_ref), self.client.user_id());
            // Reuse one SDK push context for this bounded window. Counts and
            // read projections must respect mute/push rules for encrypted text.
            if let Ok(Some(context)) = room.push_context().await {
                let indices: HashMap<_, _> = messages
                    .iter()
                    .enumerate()
                    .filter_map(|(index, message)| {
                        message.event_id.as_deref().map(|id| (id.to_owned(), index))
                    })
                    .collect();
                for item in items.iter() {
                    if let Some(event) = item.as_event()
                        && !event.is_own()
                        && let Some(index) =
                            event.event_id().and_then(|id| indices.get(id.as_str()))
                        && let Some(raw) = event.latest_json()
                    {
                        let actions = context.for_event(raw).await;
                        messages[*index].notifiable = actions
                            .iter()
                            .any(|action| matches!(action, matrix_sdk::ruma::push::Action::Notify));
                    }
                }
            }
            if messages.iter().any(|message| {
                message.edit_status.is_some()
                    || message.redaction_status.is_some()
                    || message
                        .reactions
                        .iter()
                        .any(|reaction| reaction.pending || reaction.failed)
            }) {
                super::message_actions::attach_pending_changes(&room, &mut messages).await?;
            }
            let anchor = room
                .fully_read_event_id()
                .map(|id| id.to_string())
                .or_else(|| initial_anchor.clone());
            let (fully_read_event_id, read_start_known) =
                super::read_state::read_context(items.iter().map(Arc::as_ref), &messages, anchor);
            let diagnostic_counts = trace.filter(|_| sequence == 0).map(|_| {
                (
                    messages.len(),
                    messages
                        .iter()
                        .filter(|message| matches!(message.kind, MessageKind::MissingKeys))
                        .count(),
                )
            });
            if sink
                .add(TimelineUpdate {
                    subscription_id,
                    sequence,
                    messages,
                    read_event_id: room
                        .read_receipts()
                        .latest_active
                        .map(|r| r.event_id.to_string()),
                    fully_read_event_id,
                    read_start_known,
                })
                .await
                .is_err()
            {
                break;
            }
            if let (Some(start), Some((count, missing_keys))) = (trace, diagnostic_counts) {
                eprintln!(
                    "BLOAT_TIMELINE_TRACE {}",
                    serde_json::json!({
                        "open_elapsed_us": opened_us,
                        "snapshot_elapsed_us": snapshot_us,
                        "anchor_elapsed_us": anchor_us,
                        "publish_elapsed_us": start.elapsed().as_micros(),
                        "message_count": count,
                        "missing_keys": missing_keys,
                        "historical": event_id.is_some(),
                    })
                );
            }
            sequence += 1;
            tokio::select! {
                _ = cancel.cancelled() => break,
                _ = own_receipts.next() => {},
                changes = updates.next() => {
                    let Some(changes) = changes else { break };
                    for change in changes { change.apply(&mut items); }
                }
            }
        }
        // An old subscription must never tear down a newly selected room.
        self.close_timeline(subscription_id).await;
        Ok(())
    }

    /// The SDK fetches/decrypts an event context directly. Never seek by
    /// downloading all history between a permalink and the live tail.
    pub(super) async fn open_timeline(
        &self,
        room: &matrix_sdk::Room,
        event_id: Option<&str>,
        generation: Option<u32>,
    ) -> Result<Arc<Timeline>, CoreError> {
        self.ensure_open()?;
        let room_id = room.room_id().as_str();
        if event_id.is_some()
            && let Some(timeline) = self.recent_timelines.lock().await.get(room_id, event_id)
        {
            return Ok(timeline);
        }
        let mut builder = room
            .timeline_builder()
            // Row handles must never name an item in another timeline, view or
            // process. Cached timelines retain their original namespace.
            .with_internal_id_prefix(format!("{}:", matrix_sdk::ruma::TransactionId::new()))
            .with_focus(TimelineFocus::Live {
                hide_threaded_events: true,
            })
            .track_read_marker_and_receipts(TimelineReadReceiptTracking::AllEvents);
        if let Some(id) = event_id {
            let target = matrix_sdk::ruma::EventId::parse(id).map_err(|_| {
                CoreError::new(
                    CoreErrorKind::InvalidInput,
                    "Invalid message identifier.",
                    false,
                )
            })?;
            builder = builder.with_focus(TimelineFocus::Event {
                target,
                num_context_events: 30,
                thread_mode: TimelineEventFocusThreadMode::Automatic {
                    hide_threaded_events: true,
                },
            });
        }
        let build = async move {
            builder.build().await.map(Arc::new).map_err(|_| CoreError::new(
            CoreErrorKind::RoomUnavailable,
            "Could not open this message or conversation. It may be unavailable or you may be offline.", true))
        };
        if event_id.is_none() {
            let load = {
                let mut recent = self.recent_timelines.lock().await;
                self.ensure_open()?;
                if generation
                    .is_some_and(|value| value != self.timeline_generation.load(Ordering::SeqCst))
                {
                    return Err(CoreError::new(
                        CoreErrorKind::RoomUnavailable,
                        "The room selection changed.",
                        false,
                    ));
                }
                // The cache owns this bounded build. Cancelling its UI waiter
                // does not discard a recently selected room's initial load.
                recent.load(room_id, self.stop.clone(), build)
            };
            return load.resolve().await;
        }
        let timeline = build.await?;
        // Do not hold this mutex across SDK/network work. Concurrent slow opens
        // must not hold up a newer selection or repopulate a closed session.
        let mut recent = self.recent_timelines.lock().await;
        self.ensure_open()?;
        if let Some(existing) = recent.get(room_id, event_id) {
            return Ok(existing);
        }
        recent.insert(room_id, event_id, timeline.clone());
        Ok(timeline)
    }

    pub async fn load_newer(&self, subscription_id: u32) -> Result<bool, CoreError> {
        self.ensure_open()?;
        let timeline = self
            .active_timeline
            .lock()
            .await
            .as_ref()
            .filter(|current| current.subscription_id == subscription_id)
            .map(|current| current.timeline.clone())
            .ok_or_else(|| {
                CoreError::new(
                    CoreErrorKind::RoomUnavailable,
                    "The room selection changed.",
                    false,
                )
            })?;
        timeline.paginate_forwards(50).await.map_err(|_| {
            CoreError::new(
                CoreErrorKind::Network,
                "Could not load newer messages. Try again when connected.",
                true,
            )
        })
    }

    pub async fn close_timeline(&self, subscription_id: u32) {
        let mut active = self.active_timeline.lock().await;
        if active
            .as_ref()
            .is_some_and(|current| current.subscription_id == subscription_id)
            && let Some(current) = active.take()
        {
            current.cancel.cancel();
        }
    }

    pub async fn load_earlier(&self, subscription_id: u32) -> Result<bool, CoreError> {
        self.ensure_open()?;
        let timeline = {
            let active = self.active_timeline.lock().await;
            active
                .as_ref()
                .filter(|current| current.subscription_id == subscription_id)
                .map(|current| current.timeline.clone())
        }
        .ok_or_else(|| {
            CoreError::new(
                CoreErrorKind::RoomUnavailable,
                "The room selection changed.",
                false,
            )
        })?;
        timeline.paginate_backwards(50).await.map_err(|_| {
            CoreError::new(
                CoreErrorKind::Network,
                "Could not load earlier messages. Try again when connected.",
                true,
            )
        })
    }

    pub async fn send_text(&self, room_id: String, body: String) -> Result<(), CoreError> {
        self.ensure_open()?;
        if body.trim().is_empty() || body.len() > 32_000 {
            return Err(CoreError::new(
                CoreErrorKind::InvalidInput,
                "Messages must contain text and be smaller than 32 KB.",
                false,
            ));
        }
        let _guard = self.lock_room(&room_id).await?;
        let room = self.room(&room_id)?;
        room.send_queue()
            .send(super::room_directory::message_content(body)?.into())
            .await
            .map_err(|_| {
                CoreError::new(
                    CoreErrorKind::Storage,
                    "Could not queue the message. Your draft has been kept.",
                    true,
                )
            })?;
        Ok(())
    }

    pub async fn logout(&self) -> Result<(), CoreError> {
        if let Err(error) = self.client.logout().await
            && !session_token_is_invalid(&error)
        {
            return Err(CoreError::new(
                CoreErrorKind::Network,
                "Could not sign out on the server. Your session has been kept; reconnect and try again.",
                true,
            ));
        }
        self.shutdown().await;
        Ok(())
    }

    pub async fn retry_message(
        &self,
        room_id: String,
        transaction_id: String,
    ) -> Result<(), CoreError> {
        use matrix_sdk::send_queue::LocalEchoContent;
        self.ensure_open()?;
        let _guard = self.lock_room(&room_id).await?;
        let room = self.room(&room_id)?;
        let queue = room.send_queue();
        let (echoes, _) = queue.subscribe().await.map_err(|_| {
            CoreError::new(
                CoreErrorKind::Storage,
                "Could not read the queued message.",
                true,
            )
        })?;
        let echo = echoes
            .into_iter()
            .find(|echo| echo.transaction_id.as_str() == transaction_id)
            .ok_or_else(|| {
                CoreError::new(
                    CoreErrorKind::RoomUnavailable,
                    "This message has already left the send queue.",
                    false,
                )
            })?;
        if let LocalEchoContent::Event { send_handle, .. } = echo.content {
            send_handle.unwedge().await.map_err(|_| {
                CoreError::new(
                    CoreErrorKind::Storage,
                    "Could not retry the queued message.",
                    true,
                )
            })?;
            let _lifecycle = self.queue_lifecycle.lock().await;
            self.ensure_open()?;
            queue.set_enabled(true);
        } else {
            return Err(CoreError::new(
                CoreErrorKind::InvalidInput,
                "Cancel this queued change and try the action again.",
                false,
            ));
        }
        Ok(())
    }

    async fn resume_queue(&self) -> bool {
        let _lifecycle = self.queue_lifecycle.lock().await;
        if self.stop.is_cancelled() {
            return false;
        }
        self.client.send_queue().set_enabled(true).await;
        true
    }

    /// Freeze SDK token rotation before the application commits its final
    /// record to OS credential storage. A failed secure save may release this
    /// barrier and keep the existing session/sync/queue fully live.
    pub async fn prepare_shutdown(&self) -> Result<SessionRecord, CoreError> {
        self.ensure_open()?;
        if self.view_only {
            return Err(CoreError::new(
                CoreErrorKind::InvalidInput,
                "Only the account owner may prepare session shutdown.",
                false,
            ));
        }
        let mut guard = self.shutdown_refresh.lock().await;
        if guard.is_none() {
            *guard = Some(
                tokio::time::timeout(Duration::from_secs(45), self.client.lock_session_refresh())
                    .await
                    .map_err(|_| {
                        CoreError::new(
                            CoreErrorKind::Network,
                            "Session refresh is still running. Keep Bloat open and retry quitting.",
                            true,
                        )
                    })?,
            );
        }
        self.session_record().await
    }

    pub async fn cancel_shutdown(&self) {
        self.shutdown_refresh.lock().await.take();
    }

    pub async fn shutdown(&self) {
        if !self.view_only {
            let mut guard = self.shutdown_refresh.lock().await;
            let barrier = match guard.take() {
                Some(guard) => guard,
                None => self.client.lock_session_refresh().await,
            };
            // No further token rotation can outlive the final persisted record,
            // even if an earlier SDK request observes expiry during teardown.
            barrier.close();
        }
        let _lifecycle = self.queue_lifecycle.lock().await;
        self.stop.cancel();
        if self.view_only {
            self.release_view_slot();
        } else {
            self.client.send_queue().set_enabled(false).await;
        }
        if let Some(active) = self.active_timeline.lock().await.take() {
            active.cancel.cancel();
        }
        *self.recent_timelines.lock().await = TimelineCache::default();
    }
}

impl ChatSession {
    pub(super) async fn from_client(client: Client) -> Result<Self, CoreError> {
        client.send_queue().enable_upload_progress(true);
        client.event_cache().subscribe().map_err(|_| {
            CoreError::new(
                CoreErrorKind::Storage,
                "Could not start the Matrix event cache.",
                true,
            )
        })?;
        let (notifications, _) = broadcast::channel(128);
        let notifications_ready = Arc::new(AtomicBool::new(false));
        super::notifications::install(&client, notifications.clone(), notifications_ready.clone())
            .await;
        let verification_inbox = super::verification_inbox::VerificationInbox::install(&client);
        Ok(Self {
            verification_inbox,
            notifications,
            notifications_ready,
            client: RuntimeValue::new(client),
            stop: CancellationToken::new(),
            view_only: false,
            view_slots: Arc::new(AtomicU32::new(0)),
            view_released: AtomicBool::new(false),
            sync_running: AtomicBool::new(false),
            timeline_generation: AtomicU32::new(0),
            active_timeline: Mutex::new(None),
            recent_timelines: Mutex::new(TimelineCache::default()),
            room_changes: Arc::new(Notify::new()),
            action_revision: Arc::new(AtomicU32::new(0)),
            read_updates: Arc::new(Mutex::new(())),
            queue_lifecycle: Arc::new(Mutex::new(())),
            shutdown_refresh: Mutex::new(None),
            dm_creations: Arc::new(Mutex::new(HashMap::new())),
            room_locks: Arc::new(Mutex::new(HashMap::new())),
        })
    }

    /// A bounded presentation owner. Client::clone shares SDK state: no second
    /// sync loop, event handlers, crypto store or durable queue is created.
    pub fn timeline_view(&self) -> Result<Self, CoreError> {
        self.ensure_open()?;
        if self.view_only
            || self
                .view_slots
                .compare_exchange(0, 1, Ordering::SeqCst, Ordering::SeqCst)
                .is_err()
        {
            return Err(CoreError::new(
                CoreErrorKind::InvalidInput,
                "Only one side timeline may be open per session.",
                false,
            ));
        }
        Ok(Self {
            verification_inbox: self.verification_inbox.clone(),
            client: RuntimeValue::new((*self.client).clone()),
            stop: self.stop.child_token(),
            notifications: self.notifications.clone(),
            notifications_ready: self.notifications_ready.clone(),
            view_only: true,
            view_slots: self.view_slots.clone(),
            view_released: AtomicBool::new(false),
            sync_running: AtomicBool::new(false),
            timeline_generation: AtomicU32::new(0),
            active_timeline: Mutex::new(None),
            recent_timelines: Mutex::new(TimelineCache::default()),
            room_changes: self.room_changes.clone(),
            action_revision: self.action_revision.clone(),
            read_updates: self.read_updates.clone(),
            queue_lifecycle: self.queue_lifecycle.clone(),
            shutdown_refresh: Mutex::new(None),
            dm_creations: self.dm_creations.clone(),
            room_locks: self.room_locks.clone(),
        })
    }

    fn release_view_slot(&self) {
        if self.view_only && !self.view_released.swap(true, Ordering::SeqCst) {
            self.view_slots.fetch_sub(1, Ordering::SeqCst);
        }
    }

    pub(crate) fn allows_operation(&self, op: u32) -> bool {
        !self.view_only || matches!(op, 5..=10 | 26..=29 | 34..=37 | 43..=44 | 70..=71 | 81 | 88)
    }

    pub(super) fn ensure_open(&self) -> Result<(), CoreError> {
        if self.stop.is_cancelled() {
            Err(CoreError::new(
                CoreErrorKind::Closed,
                "This session has been closed.",
                false,
            ))
        } else {
            Ok(())
        }
    }

    pub(super) fn room(&self, room_id: &str) -> Result<matrix_sdk::Room, CoreError> {
        let id = RoomId::parse(room_id)
            .map_err(|_| CoreError::new(CoreErrorKind::InvalidInput, "Invalid room ID.", false))?;
        self.client
            .get_room(&id)
            .filter(|room| room.state() == RoomState::Joined)
            .ok_or_else(|| {
                CoreError::new(
                    CoreErrorKind::RoomUnavailable,
                    "This joined room is not available.",
                    false,
                )
            })
    }

    async fn room_summaries(&self) -> Vec<RoomSummary> {
        let mut rooms = Vec::new();
        for room in self.client.joined_rooms() {
            rooms.push(super::rooms::summary(&room).await);
        }
        rooms.sort_by_cached_key(|room| room.name.to_lowercase());
        rooms
    }

    pub(super) async fn room_update(&self, sequence: u32, status: SyncStatus) -> RoomUpdate {
        // Read the revision before awaiting cached state. A command completed
        // during this snapshot will wake the owner to publish a newer revision.
        let action_revision = self.action_revision.load(Ordering::SeqCst);
        RoomUpdate {
            sequence,
            status,
            action_revision,
            rooms: self.room_summaries().await,
            invitations: self.invitation_summaries().await,
        }
    }
}

impl Drop for ChatSession {
    fn drop(&mut self) {
        self.release_view_slot();
        self.stop.cancel();
        if let Some(active) = self.active_timeline.get_mut().take() {
            active.cancel.cancel();
            self.client.defer_drop(active);
        }
        self.client
            .defer_drop(std::mem::take(self.recent_timelines.get_mut()));
    }
}

/// Restore must not let SQLite silently create replacement crypto keys for an
/// existing device. These are the pinned SDK's durable store names; disposable
/// event/media caches can be rebuilt, but the state and crypto stores cannot.
fn validate_restore_store(path: &Path) -> Result<(), CoreError> {
    use std::io::Read;
    let missing = || {
        CoreError::new(
            CoreErrorKind::Storage,
            "This account's local encryption store is missing or incomplete. Restore its backup or sign in as a new device; the saved device has not been recreated.",
            false,
        )
    };
    for name in ["matrix-sdk-state.sqlite3", "matrix-sdk-crypto.sqlite3"] {
        let file = path.join(name);
        let metadata = std::fs::symlink_metadata(&file).map_err(|_| missing())?;
        if !metadata.is_file() || metadata.len() < 100 {
            return Err(missing());
        }
        let mut header = [0u8; 16];
        std::fs::File::open(file)
            .and_then(|mut f| f.read_exact(&mut header))
            .map_err(|_| missing())?;
        if &header != b"SQLite format 3\0" {
            return Err(missing());
        }
    }
    Ok(())
}

/// Opening the store does not initialize an Olm machine or create an account.
/// A SQLite header alone cannot distinguish a complete backup from an empty
/// database. Check the encrypted SDK account before restore can generate keys.
async fn validate_restore_account(
    path: &Path,
    secret: &str,
    expected: &matrix_sdk::SessionMeta,
) -> Result<(), CoreError> {
    use matrix_sdk_crypto::store::CryptoStore;

    let invalid = || {
        CoreError::new(
            CoreErrorKind::Storage,
            "This account's local encryption identity is missing, unreadable, or does not match the saved device. Restore its backup or sign in as a new device; the saved device has not been recreated.",
            false,
        )
    };
    let store = matrix_sdk::SqliteCryptoStore::open(path, Some(secret))
        .await
        .map_err(|_| invalid())?;
    let account = store.load_account().await;
    let closed = store.close().await;
    let account = account.map_err(|_| invalid())?.ok_or_else(invalid)?;
    closed.map_err(|_| invalid())?;
    if account.user_id() != expected.user_id || account.device_id() != expected.device_id {
        return Err(invalid());
    }
    Ok(())
}

fn normalize_homeserver(input: &str) -> Result<Url, CoreError> {
    let trimmed = input.trim();
    let value = if trimmed.contains("://") {
        trimmed.to_owned()
    } else {
        format!("https://{trimmed}")
    };
    let url = Url::parse(&value).map_err(|_| {
        CoreError::new(
            CoreErrorKind::InvalidInput,
            "Enter a valid homeserver URL.",
            false,
        )
    })?;
    let loopback = matches!(url.host_str(), Some("localhost" | "127.0.0.1" | "[::1]"));
    if url.host_str().is_none()
        || !url.username().is_empty()
        || url.password().is_some()
        || url.query().is_some()
        || url.fragment().is_some()
        || !(url.scheme() == "https" || (url.scheme() == "http" && loopback))
    {
        return Err(CoreError::new(
            CoreErrorKind::InvalidInput,
            "Use an HTTPS homeserver URL. HTTP is supported only for a local test server.",
            false,
        ));
    }
    Ok(url)
}

fn is_loopback_url(url: &Url) -> bool {
    match url.host() {
        Some(url::Host::Domain("localhost")) => true,
        Some(url::Host::Ipv4(ip)) => ip.is_loopback(),
        Some(url::Host::Ipv6(ip)) => ip.is_loopback(),
        _ => false,
    }
}

fn permits_redirect(first: &Url, next: &Url) -> bool {
    first.origin() == next.origin()
        && (first.scheme() == "https" || first.scheme() == "http" && is_loopback_url(first))
}

/// Account and media transports share trust and transport requirements. Their
/// redirect policies and request budgets remain specific to each operation.
pub(super) fn transport_client_builder(
    homeserver: &Url,
    certificates: Option<Vec<reqwest::Certificate>>,
) -> reqwest::ClientBuilder {
    let mut builder = reqwest::Client::builder()
        .user_agent("matrix-rust-sdk")
        .min_tls_version(reqwest::tls::Version::TLS_1_2)
        .https_only(!is_loopback_url(homeserver));
    if let Some(certificates) = certificates {
        builder = builder.tls_certs_merge(certificates);
    }
    builder
}

fn authentication_http_client(
    homeserver: &Url,
    certificates: Option<Vec<reqwest::Certificate>>,
) -> Result<reqwest::Client, CoreError> {
    let policy = reqwest::redirect::Policy::custom(|attempt| {
        if attempt.previous().len() >= 10 {
            return attempt.error("Too many redirects");
        }
        if attempt
            .previous()
            .first()
            .is_some_and(|first| permits_redirect(first, attempt.url()))
        {
            attempt.follow()
        } else {
            // Header stripping alone does not protect a replayed password or
            // refresh-token body on 307/308. Discovery may advertise another
            // HTTPS server explicitly, but an HTTP redirect cannot move secrets.
            attempt.error("A redirect changed the request origin or transport")
        }
    });
    transport_client_builder(homeserver, certificates)
        .timeout(Duration::from_secs(30))
        .redirect(policy)
        .build()
        .map_err(|_| {
            CoreError::new(
                CoreErrorKind::Network,
                "Could not configure secure account transport.",
                false,
            )
        })
}

// Opt-in root for the disposable loopback OAuth TLS fixture. This does not
// change OS trust or disable certificate/hostname verification.
fn local_test_certificates(
    homeserver: &Url,
    path: Option<&Path>,
) -> Result<Option<Vec<reqwest::Certificate>>, CoreError> {
    use std::io::Read;
    let Some(path) = path else { return Ok(None) };
    if !is_loopback_url(homeserver) {
        return Err(CoreError::new(
            CoreErrorKind::InvalidInput,
            "The local test CA is supported only with a loopback homeserver.",
            false,
        ));
    }
    let invalid = || {
        CoreError::new(
            CoreErrorKind::Storage,
            "Could not read a valid local test CA certificate.",
            false,
        )
    };
    let mut bytes = Vec::new();
    std::fs::File::open(path)
        .map_err(|_| invalid())?
        .take(1_048_577)
        .read_to_end(&mut bytes)
        .map_err(|_| invalid())?;
    if bytes.len() > 1_048_576 {
        return Err(invalid());
    }
    let certificates = reqwest::Certificate::from_pem_bundle(&bytes).map_err(|_| invalid())?;
    if certificates.is_empty() {
        return Err(invalid());
    }
    Ok(Some(certificates))
}

pub(super) async fn build_client(
    homeserver: &str,
    data_path: &str,
    store_secret: &str,
    discover: bool,
) -> Result<Client, CoreError> {
    let url = normalize_homeserver(homeserver)?;
    if store_secret.len() < 32 {
        return Err(CoreError::new(
            CoreErrorKind::Storage,
            "A secure local store key is required.",
            false,
        ));
    }
    let path = Path::new(data_path);
    std::fs::create_dir_all(path).map_err(|_| {
        CoreError::new(
            CoreErrorKind::Storage,
            "Could not create the local account store.",
            false,
        )
    })?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o700)).map_err(|_| {
            CoreError::new(
                CoreErrorKind::Storage,
                "Could not protect the local account store.",
                false,
            )
        })?;
    }
    let test_ca = std::env::var_os("BLOAT_MATRIX_TEST_CA");
    let test_roots = local_test_certificates(&url, test_ca.as_deref().map(Path::new))?;
    let http_client = authentication_http_client(&url, test_roots.clone())?;
    let media_fetcher = super::media::BoundedMediaFetcher::new(&url, test_roots)?;
    let builder = if discover {
        Client::builder().server_name_or_homeserver_url(url.as_str())
    } else {
        Client::builder().homeserver_url(url)
    };
    let client = builder
        .http_client(http_client)
        // Keep the validated discovery destination. A login response must not
        // replace it before SDK initialization sends authenticated requests.
        .respect_login_well_known(false)
        // Do not share with unsigned devices, including devices added by an
        // account's homeserver. Compatibility never silently downgrades trust.
        .with_room_key_recipient_strategy(matrix_sdk_crypto::CollectStrategy::IdentityBasedStrategy)
        // Thread caches must ingest sync/decryption updates as well as local
        // echoes. Classic sync does not use experimental thread subscriptions.
        .with_threading_support(matrix_sdk::ThreadingSupport::Enabled {
            with_subscriptions: false,
        })
        .media_fetcher(media_fetcher)
        .handle_refresh_tokens()
        // Return persistent failures to the sync owner/send queue. The SDK's
        // default unlimited HTTP retries can otherwise hide offline state forever.
        .request_config(RequestConfig::short_retry().max_retry_time(Duration::from_secs(8)))
        .with_encryption_settings(matrix_sdk::encryption::EncryptionSettings {
            auto_enable_cross_signing: false,
            auto_enable_backups: false,
            backup_download_strategy:
                matrix_sdk::encryption::BackupDownloadStrategy::AfterDecryptionFailure,
        })
        .sqlite_store(path, Some(store_secret))
        .build()
        .await
        .map_err(super::errors::client_build_error)?;
    // Restore the normal policy on every process start, including after an
    // explicit cleanup was interrupted while using a temporary zero quota.
    client
        .media()
        .set_media_retention_policy(
            matrix_sdk::media::MediaRetentionPolicy::new()
                .with_max_cache_size(Some(256 * 1024 * 1024))
                .with_cleanup_frequency(Some(Duration::from_secs(3600))),
        )
        .await
        .map_err(|_| {
            CoreError::new(
                CoreErrorKind::Storage,
                "Could not configure encrypted media storage.",
                true,
            )
        })?;
    normalize_homeserver(client.homeserver().as_str())?;
    Ok(client)
}

pub(super) fn message_body(content: &TimelineItemContent) -> Option<(String, MessageKind)> {
    if let Some(message) = content.as_message() {
        return Some((message.body().to_owned(), MessageKind::Text));
    }
    match content {
        TimelineItemContent::MsgLike(content) => Some(match &content.kind {
            MsgLikeKind::UnableToDecrypt(_) => (
                "Waiting for encryption keys".to_owned(),
                MessageKind::MissingKeys,
            ),
            MsgLikeKind::Redacted => ("Message removed".to_owned(), MessageKind::Redacted),
            _ => (
                "This message type is not supported yet".to_owned(),
                MessageKind::Unsupported,
            ),
        }),
        _ => None,
    }
}

fn send_status(value: &EventSendState) -> MessageStatus {
    match value {
        EventSendState::NotSentYet { .. } => MessageStatus::Pending,
        EventSendState::SendingFailed { .. } => MessageStatus::Failed,
        EventSendState::Sent { .. } => MessageStatus::Sent,
    }
}

fn map_window_for_user<'a>(
    items: impl DoubleEndedIterator<Item = &'a TimelineItem>,
    user: Option<&matrix_sdk::ruma::UserId>,
) -> Vec<TimelineMessage> {
    use matrix_sdk::ruma::events::room::message::MessageType;
    use matrix_sdk_ui::timeline::EventTimelineItem;
    let mut events = items
        .rev()
        .filter_map(|item| {
            let event = item.as_event()?;
            message_body(event.content())?;
            Some((item, event))
        })
        .take(MAX_VISIBLE_MESSAGES)
        .collect::<Vec<_>>();
    events.reverse();
    let by_id: HashMap<_, _> = events
        .iter()
        .filter_map(|(_, event)| event.event_id().map(|id| (id.as_str(), *event)))
        .collect();
    let profile_name = |event: &EventTimelineItem| match event.sender_profile() {
        TimelineDetails::Ready(profile) => super::presentation::format_sender_name(
            event.sender(),
            profile.display_name.as_deref(),
            profile.display_name_ambiguous,
        ),
        _ => event.sender().to_string(),
    };
    events
        .iter()
        .map(|(item, event)| {
            let (body, kind) = message_body(event.content()).expect("filtered message content");
            let reply = event.content().in_reply_to().map(|reply| {
                // A live loaded target overrides embedded details, including edits
                // and redactions. Never keep showing a removed message's old quote.
                let (sender_id, sender_name, body, unavailable) = if let Some(target) =
                    by_id.get(reply.event_id.as_str())
                {
                    (
                        target.sender().to_string(),
                        profile_name(target),
                        message_body(target.content())
                            .map(|value| value.0)
                            .unwrap_or_else(|| "Earlier event".to_owned()),
                        false,
                    )
                } else if let TimelineDetails::Ready(target) = reply.event {
                    let name = match target.sender_profile {
                        TimelineDetails::Ready(profile) => super::presentation::format_sender_name(
                            &target.sender,
                            profile.display_name,
                            profile.display_name_ambiguous,
                        ),
                        _ => target.sender.to_string(),
                    };
                    (
                        target.sender.to_string(),
                        name,
                        message_body(&target.content)
                            .map(|value| value.0)
                            .unwrap_or_else(|| "Earlier event".to_owned()),
                        false,
                    )
                } else {
                    (
                        String::new(),
                        String::new(),
                        "Earlier message — click to load".to_owned(),
                        true,
                    )
                };
                let authenticity = by_id
                    .get(reply.event_id.as_str())
                    .map(|target| super::presentation::timeline_authenticity(target))
                    .unwrap_or(if !unavailable && event.encryption_info().is_some() {
                        Authenticity::AuthenticityNotGuaranteed
                    } else {
                        Authenticity::Unknown
                    });
                ReplyPreview {
                    authenticity,
                    event_id: reply.event_id.to_string(),
                    sender_id,
                    sender_name,
                    body: body.chars().take(280).collect(),
                    unavailable,
                }
            });
            let reactions = event
                .content()
                .reactions()
                .map(|keys| {
                    keys.iter()
                        .take(50)
                        .map(|(key, senders)| MessageReaction {
                            key: key.clone(),
                            count: senders.len().min(u32::MAX as usize) as u32,
                            senders: senders.keys().take(16).map(ToString::to_string).collect(),
                            selected: user.is_some_and(|user| senders.contains_key(user)),
                            pending: senders.values().any(|value| {
                                matches!(value.send_state, Some(EventSendState::NotSentYet { .. }))
                            }),
                            failed: senders.values().any(|value| {
                                matches!(
                                    value.send_state,
                                    Some(EventSendState::SendingFailed { .. })
                                )
                            }),
                        })
                        .collect()
                })
                .unwrap_or_default();
            let text = event.content().as_message().is_some_and(|message| {
                matches!(
                    message.msgtype(),
                    MessageType::Text(_) | MessageType::Emote(_)
                )
            });
            TimelineMessage {
                authenticity: super::presentation::timeline_authenticity(event),
                id: item.unique_id().0.clone(),
                event_id: event.event_id().map(ToString::to_string),
                transaction_id: event.transaction_id().map(ToString::to_string),
                sender_id: event.sender().to_string(),
                sender_name: profile_name(event),
                body,
                timestamp_ms: u64::from(event.timestamp().get()).min(i64::MAX as u64) as i64,
                is_own: event.is_own(),
                status: event
                    .send_state()
                    .map(send_status)
                    .unwrap_or(MessageStatus::Sent),
                kind,
                read_by: event
                    .read_receipts()
                    .keys()
                    .filter(|user| user.as_str() != event.sender().as_str())
                    .map(ToString::to_string)
                    .collect(),
                highlighted: event.is_highlighted(),
                notifiable: false,
                edited: event
                    .content()
                    .as_message()
                    .is_some_and(|message| message.is_edited()),
                reply,
                reactions,
                can_reply: event.content().as_message().is_some() && event.can_be_replied_to(),
                can_edit: text && event.is_editable(),
                can_redact: event.content().as_message().is_some()
                    && event.is_own()
                    && event.is_remote_event(),
                can_react: event.content().as_message().is_some() && event.event_id().is_some(),
                attachment: super::media::attachment(
                    event.content(),
                    event.send_state(),
                    event
                        .latest_edit_json()
                        .and_then(|raw| raw.get_field::<String>("event_id").ok().flatten())
                        .as_deref(),
                ),
                thread_root_id: event.content().thread_root().map(|id| id.to_string()),
                thread_reply_count: event
                    .content()
                    .thread_summary()
                    .map(|summary| summary.num_replies)
                    .unwrap_or(0),
                pending_changes: Vec::new(),
                edit_status: event.edit_send_state().map(send_status),
                redaction_status: event.redaction_send_state().map(send_status),
            }
        })
        .collect()
}

#[cfg(test)]
fn map_window<'a>(
    items: impl DoubleEndedIterator<Item = &'a TimelineItem>,
) -> Vec<TimelineMessage> {
    map_window_for_user(items, None)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn authentication_redirects_require_the_original_secure_origin() {
        let secure = Url::parse("https://example.test/login").unwrap();
        assert!(permits_redirect(
            &secure,
            &secure.join("/canonical/login").unwrap()
        ));
        for target in [
            "http://example.test/login",
            "https://other.test/login",
            "https://example.test:8443/login",
            "http://127.0.0.1/login",
        ] {
            assert!(!permits_redirect(&secure, &Url::parse(target).unwrap()));
        }
        let local = Url::parse("http://127.0.0.1:18008/login").unwrap();
        assert!(permits_redirect(
            &local,
            &local.join("/canonical/login").unwrap()
        ));
        assert!(!permits_redirect(
            &local,
            &Url::parse("http://127.0.0.1:18009/login").unwrap()
        ));
    }

    pub(super) fn receive_http_request(stream: &mut std::net::TcpStream) -> Vec<u8> {
        use std::io::Read;
        stream
            .set_read_timeout(Some(Duration::from_secs(3)))
            .unwrap();
        let mut request = Vec::new();
        let mut buffer = [0; 1024];
        loop {
            let size = stream.read(&mut buffer).unwrap();
            assert!(size > 0, "request ended before its body");
            request.extend_from_slice(&buffer[..size]);
            if let Some(headers_end) = request.windows(4).position(|part| part == b"\r\n\r\n") {
                let headers = std::str::from_utf8(&request[..headers_end]).unwrap();
                let length: usize = headers
                    .lines()
                    .find_map(|line| {
                        line.to_ascii_lowercase()
                            .strip_prefix("content-length:")
                            .map(|value| value.trim().parse().unwrap())
                    })
                    .unwrap_or(0);
                if request.len() >= headers_end + 4 + length {
                    return request;
                }
            }
            assert!(request.len() < 1024 * 1024);
        }
    }

    async fn rejected_token_fixture(
        operation: &'static str,
        refresh_response: Option<(u16, &str)>,
    ) -> (Client, std::thread::JoinHandle<()>) {
        use std::io::Write;
        use std::net::TcpListener;

        let server = TcpListener::bind("127.0.0.1:0").unwrap();
        server.set_nonblocking(true).unwrap();
        let origin = format!("http://{}", server.local_addr().unwrap());
        let refresh_response = refresh_response.map(|(status, body)| (status, body.to_owned()));
        let worker = std::thread::spawn(move || {
            for path in [operation, "refresh"] {
                let deadline = std::time::Instant::now() + Duration::from_secs(5);
                let mut initialization_requests = 0;
                loop {
                    let mut socket = loop {
                        match server.accept() {
                            Ok((socket, _)) => break socket,
                            Err(error)
                                if error.kind() == std::io::ErrorKind::WouldBlock
                                    && std::time::Instant::now() < deadline =>
                            {
                                std::thread::sleep(Duration::from_millis(5));
                            }
                            Err(error) => panic!("Expected {path} request: {error}"),
                        }
                    };
                    socket.set_nonblocking(false).unwrap();
                    let request = receive_http_request(&mut socket);
                    let request_text = String::from_utf8_lossy(&request);
                    let mut request_line = request_text.lines().next().unwrap().split_whitespace();
                    let method = request_line.next().unwrap();
                    let target = request_line.next().unwrap().split('?').next().unwrap();
                    let expected_method = if path == "sync" { "GET" } else { "POST" };
                    let expected =
                        method == expected_method && target == format!("/_matrix/client/v3/{path}");
                    // Restoring the real SDK also checks secret-storage/backup
                    // account data. An absent optional key must not consume the
                    // logout/refresh responses or trigger a token refresh.
                    if !expected && method == "GET" {
                        initialization_requests += 1;
                        assert!(initialization_requests <= 16);
                        let body = r#"{"errcode":"M_NOT_FOUND","error":"no fixture account data"}"#;
                        write!(socket, "HTTP/1.1 404 Not Found\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len()).unwrap();
                        continue;
                    }
                    // sync_once flushes initial SDK E2EE requests before its
                    // sync request. Complete those requests without consuming
                    // the deliberately rejected access/refresh pair.
                    if !expected
                        && method == "POST"
                        && matches!(
                            target,
                            "/_matrix/client/v3/keys/upload" | "/_matrix/client/v3/keys/query"
                        )
                    {
                        initialization_requests += 1;
                        assert!(initialization_requests <= 16);
                        let body = if target.ends_with("/upload") {
                            r#"{"one_time_key_counts":{"signed_curve25519":50}}"#
                        } else {
                            r#"{"device_keys":{},"failures":{}}"#
                        };
                        write!(socket, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len()).unwrap();
                        continue;
                    }
                    assert!(
                        expected,
                        "Unexpected fixture request: {}",
                        String::from_utf8_lossy(&request).lines().next().unwrap()
                    );
                    if path == "refresh" {
                        assert!(request.ends_with(br#"{"refresh_token":"synthetic-refresh"}"#));
                    }
                    let response = if path == operation {
                        Some((
                            401,
                            r#"{"errcode":"M_UNKNOWN_TOKEN","error":"revoked access token"}"#,
                        ))
                    } else {
                        refresh_response
                            .as_ref()
                            .map(|(status, body)| (*status, body.as_str()))
                    };
                    if let Some((status, body)) = response {
                        write!(socket, "HTTP/1.1 {status} Fixture\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len()).unwrap();
                    }
                    break;
                }
            }
        });
        let client = Client::builder()
            .homeserver_url(origin)
            .server_versions([matrix_sdk::ruma::api::MatrixVersion::V1_11])
            .handle_refresh_tokens()
            .with_encryption_settings(matrix_sdk::encryption::EncryptionSettings {
                auto_enable_cross_signing: false,
                auto_enable_backups: false,
                ..Default::default()
            })
            .request_config(
                RequestConfig::new()
                    .retry_limit(0)
                    .timeout(Duration::from_secs(2)),
            )
            .build()
            .await
            .unwrap();
        client
            .restore_session(matrix_sdk::authentication::matrix::MatrixSession {
                meta: matrix_sdk::SessionMeta {
                    user_id: matrix_sdk::ruma::UserId::parse("@fixture:localhost").unwrap(),
                    device_id: "FIXTURE".into(),
                },
                tokens: matrix_sdk::authentication::SessionTokens {
                    access_token: "synthetic-access".to_owned(),
                    refresh_token: Some("synthetic-refresh".to_owned()),
                },
            })
            .await
            .unwrap();
        (client, worker)
    }

    #[tokio::test]
    async fn logout_accepts_definite_revocation_after_automatic_refresh() {
        let (client, worker) = rejected_token_fixture(
            "logout",
            Some((
                401,
                r#"{"errcode":"M_UNKNOWN_TOKEN","error":"revoked refresh token"}"#,
            )),
        )
        .await;
        let session = ChatSession::from_client(client).await.unwrap();
        session.logout().await.unwrap();
        assert!(session.stop.is_cancelled());
        worker.join().unwrap();
    }

    #[tokio::test]
    async fn room_actions_classify_nested_and_cached_refresh_rejections() {
        for (response, invalid) in [
            (
                Some((
                    401,
                    r#"{"errcode":"M_UNKNOWN_TOKEN","error":"revoked refresh token"}"#,
                )),
                true,
            ),
            (
                Some((
                    403,
                    r#"{"errcode":"M_FORBIDDEN","error":"request refused"}"#,
                )),
                false,
            ),
            (
                Some((
                    503,
                    r#"{"errcode":"M_UNKNOWN","error":"temporarily unavailable"}"#,
                )),
                false,
            ),
            (Some((401, "malformed response")), false),
            (None, false),
        ] {
            let (client, worker) = rejected_token_fixture("logout", response).await;
            let error = client.logout().await.unwrap_err();
            assert!(error.client_api_error_kind().is_none());
            assert_eq!(session_token_is_invalid(&error), invalid);
            let matrix_sdk::Error::Http(http) = error else {
                panic!("Expected SDK HTTP error")
            };
            let cached =
                matrix_sdk::Error::Http(Box::new(matrix_sdk::HttpError::Cached(Arc::new(*http))));
            assert_eq!(session_token_is_invalid(&cached), invalid);
            let mapped = super::super::rooms::action_error("join this room", &cached);
            assert_eq!(
                mapped.kind,
                if invalid {
                    CoreErrorKind::SessionExpired
                } else {
                    CoreErrorKind::Network
                }
            );
            assert_eq!(mapped.retryable, !invalid);
            worker.join().unwrap();
        }
    }

    #[tokio::test]
    async fn logout_keeps_sessions_after_unproven_refresh_failures() {
        for response in [
            Some((
                403,
                r#"{"errcode":"M_FORBIDDEN","error":"request refused"}"#,
            )),
            Some((
                503,
                r#"{"errcode":"M_UNKNOWN","error":"temporarily unavailable"}"#,
            )),
            Some((401, "malformed response")),
            None,
        ] {
            let (client, worker) = rejected_token_fixture("logout", response).await;
            let session = ChatSession::from_client(client).await.unwrap();
            let error = session.logout().await.unwrap_err();
            assert_eq!(error.kind, CoreErrorKind::Network);
            assert!(error.retryable);
            assert!(!session.stop.is_cancelled());
            session.shutdown().await;
            worker.join().unwrap();
        }
    }

    #[tokio::test]
    async fn sync_rooms_rejects_duplicates_and_releases_completed_or_dropped_owners() {
        let directory = tempfile::tempdir().unwrap();
        let client = build_client(
            "http://127.0.0.1:1",
            directory.path().to_str().unwrap(),
            "disposable-local-store-key-32-characters",
            false,
        )
        .await
        .unwrap();
        let session = ChatSession::from_client(client).await.unwrap();

        for cancel in [false, true] {
            let (started, observed) = tokio::sync::oneshot::channel();
            let mut started = Some(started);
            let (release, released) = tokio::sync::oneshot::channel();
            let mut released = Some(released);
            let mut sync = Box::pin(session.sync_rooms(|update| {
                assert_eq!(update.status, SyncStatus::Connecting);
                started.take().unwrap().send(()).unwrap();
                let released = released.take().unwrap();
                async move { released.await.unwrap() }
            }));
            tokio::select! {
                result = observed => result.unwrap(),
                result = &mut sync => panic!("Sync ended before publishing: {result:?}"),
                _ = tokio::time::sleep(Duration::from_secs(3)) => panic!("Sync did not publish"),
            }

            // Rejected subscriptions must leave the existing owner intact.
            for _ in 0..2 {
                let error = session
                    .sync_rooms(|_| std::future::ready(false))
                    .await
                    .unwrap_err();
                assert_eq!(error.kind, CoreErrorKind::InvalidInput);
                assert!(!error.retryable);
            }
            if cancel {
                drop(sync);
            } else {
                release.send(false).unwrap();
                sync.await.unwrap();
            }

            // Both a closed stream and a cancelled subscription permit a new
            // real sync owner without shutting down the shared session.
            let mut published = false;
            session
                .sync_rooms(|_| {
                    published = true;
                    std::future::ready(false)
                })
                .await
                .unwrap();
            assert!(published);
        }
        session.shutdown().await;
    }

    #[tokio::test]
    async fn sync_rooms_classifies_refresh_rejections_as_terminal_only_when_invalid() {
        for (response, invalid) in [
            (
                Some((
                    401,
                    r#"{"errcode":"M_UNKNOWN_TOKEN","error":"revoked refresh token"}"#,
                )),
                true,
            ),
            (
                Some((
                    403,
                    r#"{"errcode":"M_FORBIDDEN","error":"request refused"}"#,
                )),
                false,
            ),
            (
                Some((
                    503,
                    r#"{"errcode":"M_UNKNOWN","error":"temporarily unavailable"}"#,
                )),
                false,
            ),
            (Some((401, "malformed response")), false),
            (None, false),
        ] {
            let (client, worker) = rejected_token_fixture("sync", response).await;
            let session = ChatSession::from_client(client).await.unwrap();
            let mut statuses = Vec::new();
            tokio::time::timeout(
                Duration::from_secs(3),
                session.sync_rooms(|update| {
                    let keep_open = update.status != SyncStatus::Reconnecting;
                    statuses.push(update.status);
                    std::future::ready(keep_open)
                }),
            )
            .await
            .unwrap()
            .unwrap();
            assert_eq!(statuses.first(), Some(&SyncStatus::Connecting));
            assert_eq!(
                statuses.last(),
                Some(&if invalid {
                    SyncStatus::SessionExpired
                } else {
                    SyncStatus::Reconnecting
                })
            );
            assert!(!session.sync_running.load(Ordering::SeqCst));
            assert!(!session.stop.is_cancelled());
            session.shutdown().await;
            worker.join().unwrap();
        }
    }

    #[test]
    fn session_errors_classify_only_definite_oauth_refresh_invalid_grants() {
        use matrix_sdk::authentication::oauth::error::{
            BasicErrorResponse, BasicErrorResponseType, HttpClientError, OAuthError,
            RequestTokenError,
        };

        let server_error = |kind| {
            OAuthError::RefreshToken(RequestTokenError::ServerResponse(BasicErrorResponse::new(
                kind, None, None,
            )))
        };
        for (oauth, invalid) in [
            (server_error(BasicErrorResponseType::InvalidGrant), true),
            (server_error(BasicErrorResponseType::InvalidClient), false),
            (server_error(BasicErrorResponseType::InvalidRequest), false),
            (
                OAuthError::RefreshToken(RequestTokenError::Request(HttpClientError::Io(
                    std::io::Error::new(std::io::ErrorKind::ConnectionRefused, "synthetic refusal"),
                ))),
                false,
            ),
            (
                OAuthError::RefreshToken(RequestTokenError::Other("malformed response".to_owned())),
                false,
            ),
            (OAuthError::NotAuthenticated, false),
        ] {
            let error = matrix_sdk::Error::Http(Box::new(matrix_sdk::HttpError::Cached(Arc::new(
                matrix_sdk::HttpError::RefreshToken(matrix_sdk::RefreshTokenError::OAuth(
                    Arc::new(oauth),
                )),
            ))));
            assert_eq!(session_token_is_invalid(&error), invalid);
            let mapped = super::super::rooms::action_error("join this room", &error);
            assert_eq!(
                mapped.kind,
                if invalid {
                    CoreErrorKind::SessionExpired
                } else {
                    CoreErrorKind::Network
                }
            );
            assert_eq!(mapped.retryable, !invalid);
        }
        let direct_oauth =
            matrix_sdk::Error::OAuth(Box::new(server_error(BasicErrorResponseType::InvalidGrant)));
        assert!(!session_token_is_invalid(&direct_oauth));
    }

    #[tokio::test]
    async fn authentication_transport_blocks_cross_origin_replay_but_keeps_same_origin_posts() {
        use std::io::Write;
        use std::net::TcpListener;
        const BODY: &str = "password=disposable-test-value";
        for status in [307, 308] {
            for same_origin in [false, true] {
                let server = TcpListener::bind("127.0.0.1:0").unwrap();
                let other = TcpListener::bind("127.0.0.1:0").unwrap();
                other.set_nonblocking(true).unwrap();
                let origin = format!("http://{}", server.local_addr().unwrap());
                let target = if same_origin {
                    origin.clone()
                } else {
                    format!("http://{}", other.local_addr().unwrap())
                };
                let worker = std::thread::spawn(move || {
                    let (mut socket, _) = server.accept().unwrap();
                    let first = receive_http_request(&mut socket);
                    assert!(first.ends_with(BODY.as_bytes()));
                    write!(socket, "HTTP/1.1 {status} Redirect\r\nLocation: {target}/canonical/login\r\nContent-Length: 0\r\nConnection: close\r\n\r\n").unwrap();
                    drop(socket);
                    if same_origin {
                        let (mut socket, _) = server.accept().unwrap();
                        let second = receive_http_request(&mut socket);
                        assert!(second.starts_with(b"POST /canonical/login "));
                        assert!(second.ends_with(BODY.as_bytes()));
                        socket.write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}").unwrap();
                    }
                });
                let url = Url::parse(&format!("{origin}/login")).unwrap();
                let client = authentication_http_client(&url, None).unwrap();
                let result = client.post(url).body(BODY).send().await;
                if same_origin {
                    assert_eq!(result.unwrap().status(), reqwest::StatusCode::OK);
                } else {
                    assert!(result.unwrap_err().is_redirect());
                    assert!(
                        matches!(other.accept(), Err(error) if error.kind() == std::io::ErrorKind::WouldBlock)
                    );
                }
                worker.join().unwrap();
            }
        }
    }

    #[tokio::test]
    async fn production_authentication_transport_refuses_plain_http_before_connecting() {
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        listener.set_nonblocking(true).unwrap();
        let client =
            authentication_http_client(&Url::parse("https://example.test").unwrap(), None).unwrap();
        assert!(
            client
                .post(format!("http://{}/login", listener.local_addr().unwrap()))
                .body("synthetic")
                .send()
                .await
                .is_err()
        );
        assert!(
            matches!(listener.accept(), Err(error) if error.kind() == std::io::ErrorKind::WouldBlock)
        );
    }

    #[test]
    fn missing_or_partial_restore_store_is_rejected_without_creating_files() {
        let directory = tempfile::tempdir().unwrap();
        let missing = directory.path().join("missing");
        assert!(validate_restore_store(&missing).is_err());
        assert!(!missing.exists());
        assert!(validate_restore_store(directory.path()).is_err());
        for name in ["matrix-sdk-state.sqlite3", "matrix-sdk-crypto.sqlite3"] {
            std::fs::write(directory.path().join(name), b"partial").unwrap();
        }
        assert!(validate_restore_store(directory.path()).is_err());
    }

    #[tokio::test]
    async fn restore_rejects_empty_crypto_account_without_creating_keys() {
        use matrix_sdk_crypto::store::CryptoStore;
        let directory = tempfile::tempdir().unwrap();
        let secret = "disposable-test-store-secret-32-characters";
        // A normal, encrypted SDK store with valid SQLite headers but no login
        // account is indistinguishable from a schema-only incomplete backup.
        let client = build_client(
            "http://127.0.0.1:1",
            directory.path().to_str().unwrap(),
            secret,
            false,
        )
        .await
        .unwrap();
        drop(client);
        validate_restore_store(directory.path()).unwrap();
        let error = ChatSession::restore(
            "http://127.0.0.1:1".into(),
            r#"{"user_id":"@restore:test","device_id":"EXISTING","access_token":"disposable"}"#
                .into(),
            directory.path().to_str().unwrap().into(),
            secret.into(),
        )
        .await
        .err()
        .expect("restore must not initialize a missing account");
        assert_eq!(error.kind, CoreErrorKind::Storage);
        let store = matrix_sdk::SqliteCryptoStore::open(directory.path(), Some(secret))
            .await
            .unwrap();
        assert!(store.load_account().await.unwrap().is_none());
        store.close().await.unwrap();
    }

    #[tokio::test]
    async fn restore_validates_encrypted_account_identity_and_preserves_keys() {
        use matrix_sdk_crypto::{
            Account,
            store::{CryptoStore, types::PendingChanges},
        };
        let directory = tempfile::tempdir().unwrap();
        let secret = "disposable-test-store-secret-32-characters";
        let user = matrix_sdk::ruma::user_id!("@restore:test");
        let device = matrix_sdk::ruma::device_id!("EXISTING");
        let account = Account::with_device_id(user, device);
        let keys = account.identity_keys();
        let store = matrix_sdk::SqliteCryptoStore::open(directory.path(), Some(secret))
            .await
            .unwrap();
        store
            .save_pending_changes(PendingChanges {
                account: Some(account),
            })
            .await
            .unwrap();
        store.close().await.unwrap();
        let expected = matrix_sdk::SessionMeta {
            user_id: user.to_owned(),
            device_id: device.to_owned(),
        };
        validate_restore_account(directory.path(), secret, &expected)
            .await
            .unwrap();
        for mismatch in [
            matrix_sdk::SessionMeta {
                user_id: matrix_sdk::ruma::user_id!("@other:test").to_owned(),
                ..expected.clone()
            },
            matrix_sdk::SessionMeta {
                device_id: matrix_sdk::ruma::device_id!("OTHER").to_owned(),
                ..expected.clone()
            },
        ] {
            assert_eq!(
                validate_restore_account(directory.path(), secret, &mismatch)
                    .await
                    .unwrap_err()
                    .kind,
                CoreErrorKind::Storage
            );
        }
        assert_eq!(
            validate_restore_account(directory.path(), "incorrect-store-secret", &expected)
                .await
                .unwrap_err()
                .kind,
            CoreErrorKind::Storage
        );
        let store = matrix_sdk::SqliteCryptoStore::open(directory.path(), Some(secret))
            .await
            .unwrap();
        assert_eq!(
            store.load_account().await.unwrap().unwrap().identity_keys(),
            keys
        );
        store.close().await.unwrap();
    }

    #[tokio::test]
    async fn shutdown_orders_queue_enablement_and_late_resumption() {
        let directory = tempfile::tempdir().unwrap();
        let client = build_client(
            "http://127.0.0.1:1",
            directory.path().to_str().unwrap(),
            "disposable-local-store-key-32-characters",
            false,
        )
        .await
        .unwrap();
        let session = Arc::new(ChatSession::from_client(client).await.unwrap());
        let gate = session.queue_lifecycle.lock().await;
        let owner = session.clone();
        let closing = tokio::spawn(async move { owner.shutdown().await });
        tokio::task::yield_now().await;
        let owner = session.clone();
        let resuming = tokio::spawn(async move { owner.resume_queue().await });
        drop(gate);
        closing.await.unwrap();
        assert!(!resuming.await.unwrap());
        assert!(!session.client.send_queue().is_enabled());
        assert!(!session.resume_queue().await);
    }

    #[test]
    fn local_test_ca_never_changes_remote_server_trust() {
        let url = Url::parse("https://example.test").unwrap();
        let error = local_test_certificates(&url, Some(Path::new("unused-ca.pem"))).unwrap_err();
        assert_eq!(error.kind, CoreErrorKind::InvalidInput);
    }

    #[test]
    fn invalid_local_test_ca_fails_closed() {
        let root = tempfile::tempdir().unwrap();
        let file = root.path().join("ca.pem");
        let url = Url::parse("http://127.0.0.1:1").unwrap();
        for contents in [None, Some(&b""[..]), Some(&b"not a certificate"[..])] {
            if let Some(bytes) = contents {
                std::fs::write(&file, bytes).unwrap();
            }
            let error = local_test_certificates(&url, Some(&file)).unwrap_err();
            assert_eq!(error.kind, CoreErrorKind::Storage);
        }
    }

    #[tokio::test]
    async fn native_session_can_be_released_outside_the_async_runtime() {
        let directory = tempfile::tempdir().unwrap();
        let client = build_client(
            "http://127.0.0.1:1",
            directory.path().to_str().unwrap(),
            "disposable-local-store-key-32-characters",
            false,
        )
        .await
        .unwrap();
        let session = ChatSession::from_client(client).await.unwrap();
        std::thread::spawn(move || drop(session))
            .join()
            .expect("Dart-thread session cleanup must not panic");
        tokio::task::yield_now().await;
    }

    #[tokio::test]
    async fn side_view_shares_sdk_ownership_and_has_independent_cancellation() {
        let directory = tempfile::tempdir().unwrap();
        let client = build_client(
            "http://127.0.0.1:1",
            directory.path().to_str().unwrap(),
            "disposable-local-store-key-32-characters",
            false,
        )
        .await
        .unwrap();
        let parent = ChatSession::from_client(client).await.unwrap();
        let view = parent.timeline_view().unwrap();
        assert!(Arc::ptr_eq(&parent.room_locks, &view.room_locks));
        assert!(Arc::ptr_eq(&parent.read_updates, &view.read_updates));
        assert!(Arc::ptr_eq(&parent.action_revision, &view.action_revision));
        assert!(Arc::ptr_eq(
            &parent.verification_inbox,
            &view.verification_inbox
        ));
        assert!(parent.timeline_view().is_err());
        assert!(view.timeline_view().is_err());
        for op in [4, 11, 12, 14, 18, 24, 25, 76, 82, 86] {
            assert!(!view.allows_operation(op), "side view accepted {op}");
        }
        for op in [5, 6, 7, 10, 26, 37, 43, 70, 71, 81] {
            assert!(view.allows_operation(op));
        }
        view.shutdown().await;
        assert!(view.ensure_open().is_err());
        assert!(parent.ensure_open().is_ok());
        let next = parent.timeline_view().unwrap();
        drop(view); // Cannot release the replacement's slot a second time.
        assert!(parent.timeline_view().is_err());
        parent.shutdown().await;
        assert!(next.ensure_open().is_err());
        assert!(parent.timeline_view().is_err());
    }

    #[test]
    fn homeserver_validation_never_sends_credentials_over_remote_http() {
        for invalid in [
            "http://example.org",
            "ftp://example.org",
            "https://user:secret@example.org",
            "https://example.org?token=secret",
            "",
        ] {
            assert!(normalize_homeserver(invalid).is_err(), "accepted {invalid}");
        }
        assert_eq!(
            normalize_homeserver(" matrix.org ").unwrap().as_str(),
            "https://matrix.org/"
        );
        assert!(normalize_homeserver("http://127.0.0.1:18008").is_ok());
    }

    #[tokio::test]
    #[ignore = "requires the disposable loopback homeserver: tool/test_matrix.sh"]
    async fn local_encrypted_roundtrip_and_restore() {
        use matrix_sdk::ruma::{
            api::client::room::{create_room, get_room_event},
            serde::Raw,
        };

        let server = std::env::var("BLOAT_TEST_SERVER").expect("local test server URL");
        assert_eq!(Url::parse(&server).unwrap().host_str(), Some("127.0.0.1"));
        let mut credentials = String::new();
        std::io::stdin()
            .read_line(&mut credentials)
            .expect("private fixture pipe");
        let credentials: serde_json::Value =
            serde_json::from_str(&credentials).expect("fixture credentials");
        let password = credentials["password"]
            .as_str()
            .expect("disposable password")
            .to_owned();
        let alice_name = "probe_alice".to_owned();
        let bob_name = "probe_bob".to_owned();
        let alice_dir = tempfile::tempdir().unwrap();
        let bob_dir = tempfile::tempdir().unwrap();
        let secret = "bloat-local-test-key-not-a-real-account-secret".to_owned();
        let data_path = alice_dir.path().to_str().unwrap().to_owned();
        let alice = ChatSession::login(
            server.clone(),
            alice_name,
            password.clone(),
            data_path.clone(),
            secret.clone(),
        )
        .await
        .unwrap();
        let bob = ChatSession::login(
            server.clone(),
            bob_name,
            password.clone(),
            bob_dir.path().to_str().unwrap().to_owned(),
            secret.clone(),
        )
        .await
        .unwrap();
        let settings = || SyncSettings::default().timeout(Duration::from_millis(50));
        alice.client.sync_once(settings()).await.unwrap();
        bob.client.sync_once(settings()).await.unwrap();

        // Establish disposable trusted clients, then verify a fresh Bloat device.
        for client in [&alice.client, &bob.client] {
            if let Err(error) = client.encryption().bootstrap_cross_signing(None).await {
                use matrix_sdk::ruma::api::client::uiaa;
                let response = error.as_uiaa_response().expect("password UIAA challenge");
                let mut auth = uiaa::Password::new(
                    uiaa::UserIdentifier::Matrix(uiaa::MatrixUserIdentifier::new(
                        client.user_id().unwrap().to_string(),
                    )),
                    password.clone(),
                );
                auth.session = response.session.clone();
                client
                    .encryption()
                    .bootstrap_cross_signing(Some(uiaa::AuthData::Password(auth)))
                    .await
                    .unwrap();
            }
        }

        let new_device_dir = tempfile::tempdir().unwrap();
        let new_device = ChatSession::login(
            server.clone(),
            "probe_alice".to_owned(),
            password.clone(),
            new_device_dir.path().to_str().unwrap().to_owned(),
            secret.clone(),
        )
        .await
        .unwrap();
        new_device.client.sync_once(settings()).await.unwrap();
        assert!(!new_device.security_status().await.unwrap().verified);
        // The trusted client must learn the newly uploaded device keys before
        // receiving its request (as an already-running client does on sync).
        alice
            .client
            .encryption()
            .request_user_identity(alice.client.user_id().unwrap())
            .await
            .unwrap();
        let verification = new_device.request_device_verification().await.unwrap();
        let flow_id = verification.request.flow_id().to_owned();
        let own_id = alice.client.user_id().unwrap();
        let (mut started, mut accepted, mut trusted_accepted, mut confirmed) =
            (false, false, false, false);
        let mut verified = false;
        for _ in 0..80 {
            alice.client.sync_once(settings()).await.unwrap();
            new_device.client.sync_once(settings()).await.unwrap();
            if !trusted_accepted
                && let Some(request) = alice
                    .client
                    .encryption()
                    .get_verification_request(own_id, &flow_id)
                    .await
            {
                request.accept().await.unwrap();
                trusted_accepted = true;
            }
            let update = verification
                .update(&mut started, &mut accepted)
                .await
                .unwrap();
            if let Some(sas) = alice
                .client
                .encryption()
                .get_verification(own_id, &flow_id)
                .await
                .and_then(|value| value.sas())
            {
                sas.accept().await.unwrap();
                if update.stage == "compare" && sas.can_be_presented() && !confirmed {
                    let (a, b, c) = sas.decimals().unwrap();
                    assert_eq!(update.decimals, [a, b, c]);
                    assert_eq!(update.emoji.len(), 7);
                    verification.confirm().await.unwrap();
                    sas.confirm().await.unwrap();
                    confirmed = true;
                }
            }
            if update.stage == "done" {
                verified = true;
                break;
            }
            tokio::time::sleep(Duration::from_millis(75)).await;
        }
        assert!(verified, "the two devices complete real SAS verification");
        for _ in 0..20 {
            alice.client.sync_once(settings()).await.unwrap();
            new_device.client.sync_once(settings()).await.unwrap();
            new_device
                .client
                .encryption()
                .request_user_identity(own_id)
                .await
                .unwrap();
            if new_device.security_status().await.unwrap().verified {
                break;
            }
            tokio::time::sleep(Duration::from_millis(75)).await;
        }
        assert!(new_device.security_status().await.unwrap().verified);
        new_device.shutdown().await;

        // Enable secret storage without replacing any prior identity/backup.
        for _ in 0..20 {
            alice.client.sync_once(settings()).await.unwrap();
            if alice.security_status().await.unwrap().recovery == "disabled" {
                break;
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
        let recovery_key = alice.enable_key_recovery().await.unwrap();
        assert!(
            alice.enable_key_recovery().await.is_err(),
            "existing recovery is never replaced"
        );
        let mut request = create_room::v3::Request::new();
        request.name = Some("Bloat local encrypted probe".to_owned());
        request.invite = vec![bob.client.user_id().unwrap().to_owned()];
        request.initial_state = vec![
            Raw::from_json_string(
                serde_json::json!({
                    "type": "m.room.encryption", "state_key": "",
                    "content": { "algorithm": "m.megolm.v1.aes-sha2" }
                })
                .to_string(),
            )
            .unwrap(),
        ];
        let room = alice.client.create_room(request).await.unwrap();
        let room_id = room.room_id().to_owned();
        bob.client.sync_once(settings()).await.unwrap();
        bob.client.join_room_by_id(&room_id).await.unwrap();
        alice.client.sync_once(settings()).await.unwrap();
        bob.client.sync_once(settings()).await.unwrap();
        assert!(
            alice
                .room(room_id.as_str())
                .unwrap()
                .encryption_state()
                .is_encrypted()
        );
        let alice_timeline = alice
            .room(room_id.as_str())
            .unwrap()
            .timeline()
            .await
            .unwrap();
        let bob_timeline = Arc::new(
            bob.room(room_id.as_str())
                .unwrap()
                .timeline()
                .await
                .unwrap(),
        );

        let mut alerts = bob.notifications.subscribe();
        bob.notifications_ready.store(true, Ordering::SeqCst);

        // Pause the SDK queue so local-echo identity can be observed reliably.
        alice.client.send_queue().set_enabled(false).await;
        alice
            .send_text(room_id.to_string(), "Encrypted hello from Bloat".to_owned())
            .await
            .unwrap();
        let pending = wait_for_message(&alice_timeline, "Encrypted hello from Bloat").await;
        assert_eq!(pending.status, MessageStatus::Pending);
        alice
            .retry_message(room_id.to_string(), pending.transaction_id.clone().unwrap())
            .await
            .unwrap();
        alice.client.send_queue().set_enabled(true).await;
        let mut received = None;
        for _ in 0..40 {
            alice.client.sync_once(settings()).await.unwrap();
            bob.client.sync_once(settings()).await.unwrap();
            let items = bob_timeline.items().await;
            received = map_window(items.iter().map(Arc::as_ref))
                .into_iter()
                .find(|message| message.body == "Encrypted hello from Bloat");
            if received.is_some() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
        let received = received.expect("recipient decrypts the queued message");
        let alert = tokio::time::timeout(Duration::from_secs(5), alerts.recv())
            .await
            .unwrap()
            .unwrap();
        assert_eq!(alert.room_id, room_id.as_str());
        assert_ne!(alert.sender_id, bob.client.user_id().unwrap().as_str());
        let first_read = alert.event_id.clone();
        let baseline =
            super::super::read_state::initial_anchor(&bob.room(room_id.as_str()).unwrap())
                .await
                .unwrap()
                .unwrap();
        bob.advance_read_state(room_id.to_string(), first_read.clone(), None, false)
            .await
            .unwrap();
        for _ in 0..3 {
            bob.client.sync_once(settings()).await.unwrap();
        }
        assert_eq!(
            bob.room(room_id.as_str())
                .unwrap()
                .fully_read_event_id()
                .unwrap()
                .as_str(),
            baseline
        );
        let seed_items = bob_timeline.items().await;
        let seed_messages = map_window(seed_items.iter().map(Arc::as_ref));
        let (_, start_known) = super::super::read_state::read_context(
            seed_items.iter().map(Arc::as_ref),
            &seed_messages,
            Some(baseline.clone()),
        );
        assert!(
            start_known,
            "hidden SDK markers resolve the start of readable messages"
        );
        bob.advance_read_state(
            room_id.to_string(),
            first_read.clone(),
            Some(first_read.clone()),
            false,
        )
        .await
        .unwrap();
        // A private read clears Bob's state without exposing it to Alice.
        for _ in 0..3 {
            bob.client.sync_once(settings()).await.unwrap();
            alice.client.sync_once(settings()).await.unwrap();
        }
        use matrix_sdk::ruma::events::receipt::{ReceiptThread, ReceiptType};
        let bob_room = bob.room(room_id.as_str()).unwrap();
        let alice_room = alice.room(room_id.as_str()).unwrap();
        assert_eq!(
            bob_room
                .load_user_receipt(
                    ReceiptType::ReadPrivate,
                    &ReceiptThread::Unthreaded,
                    bob.client.user_id().unwrap()
                )
                .await
                .unwrap()
                .unwrap()
                .0
                .as_str(),
            first_read
        );
        assert!(
            alice_room
                .load_user_receipt(
                    ReceiptType::Read,
                    &ReceiptThread::Unthreaded,
                    bob.client.user_id().unwrap()
                )
                .await
                .unwrap()
                .is_none()
        );
        // Enabling public sharing publishes the same position even though its
        // private receipt already exists. Other clients update without reopening.
        bob.advance_read_state(room_id.to_string(), first_read.clone(), None, true)
            .await
            .unwrap();
        for _ in 0..3 {
            bob.client.sync_once(settings()).await.unwrap();
            alice.client.sync_once(settings()).await.unwrap();
        }
        assert_eq!(
            alice_room
                .load_user_receipt(
                    ReceiptType::Read,
                    &ReceiptThread::Unthreaded,
                    bob.client.user_id().unwrap()
                )
                .await
                .unwrap()
                .unwrap()
                .0
                .as_str(),
            first_read
        );
        let read_message = wait_for_message(&alice_timeline, "Encrypted hello from Bloat").await;
        assert!(
            read_message
                .read_by
                .iter()
                .any(|id| id == bob.client.user_id().unwrap().as_str())
        );
        // Seen receipts may move beyond a gap, but fully-read must remain at
        // the contiguous frontier until the intervening content is read.
        alice
            .send_text(room_id.to_string(), "Gap read probe".to_owned())
            .await
            .unwrap();
        for _ in 0..3 {
            alice.client.sync_once(settings()).await.unwrap();
            bob.client.sync_once(settings()).await.unwrap();
        }
        alice
            .send_text(room_id.to_string(), "Latest read probe".to_owned())
            .await
            .unwrap();
        for _ in 0..3 {
            alice.client.sync_once(settings()).await.unwrap();
            bob.client.sync_once(settings()).await.unwrap();
        }
        let latest = wait_for_message(&bob_timeline, "Latest read probe")
            .await
            .event_id
            .unwrap();
        bob.advance_read_state(
            room_id.to_string(),
            latest.clone(),
            Some(first_read.clone()),
            true,
        )
        .await
        .unwrap();
        for _ in 0..3 {
            bob.client.sync_once(settings()).await.unwrap();
            alice.client.sync_once(settings()).await.unwrap();
        }
        assert_eq!(bob_room.fully_read_event_id().unwrap().as_str(), first_read);
        let bounded_items = bob_timeline.items().await;
        let tail = map_window(bounded_items.iter().map(Arc::as_ref))
            .into_iter()
            .filter(|message| message.event_id.as_deref() == Some(latest.as_str()))
            .collect::<Vec<_>>();
        let (_, start_known) = super::super::read_state::read_context(
            bounded_items.iter().map(Arc::as_ref),
            &tail,
            Some(first_read.clone()),
        );
        assert!(
            !start_known,
            "a cropped window must not erase an intervening unread gap"
        );
        assert_eq!(
            bob_room
                .load_user_receipt(
                    ReceiptType::ReadPrivate,
                    &ReceiptThread::Unthreaded,
                    bob.client.user_id().unwrap()
                )
                .await
                .unwrap()
                .unwrap()
                .0
                .as_str(),
            latest
        );
        // Delayed/retried older work cannot rewind an existing receipt.
        bob.advance_read_state(
            room_id.to_string(),
            first_read.clone(),
            Some(first_read),
            true,
        )
        .await
        .unwrap();
        bob.client.sync_once(settings()).await.unwrap();
        assert_eq!(
            bob_room
                .load_user_receipt(
                    ReceiptType::ReadPrivate,
                    &ReceiptThread::Unthreaded,
                    bob.client.user_id().unwrap()
                )
                .await
                .unwrap()
                .unwrap()
                .0
                .as_str(),
            latest
        );
        bob.advance_read_state(
            room_id.to_string(),
            latest.clone(),
            Some(latest.clone()),
            true,
        )
        .await
        .unwrap();
        for _ in 0..3 {
            bob.client.sync_once(settings()).await.unwrap();
            alice.client.sync_once(settings()).await.unwrap();
        }
        assert_eq!(bob_room.fully_read_event_id().unwrap().as_str(), latest);
        let on_alice = wait_for_message(&alice_timeline, "Latest read probe").await;
        assert!(
            on_alice
                .read_by
                .iter()
                .any(|id| id == bob.client.user_id().unwrap().as_str())
        );
        // The latest-event service is lazy. Registering a summary must produce
        // an event fence so delayed unread snapshots cannot hide new arrivals.
        let mut fenced = false;
        for _ in 0..100 {
            let summary = crate::api::rooms::summary(&bob_room).await;
            if summary.latest_event_id.as_deref() == Some(latest.as_str()) {
                fenced = true;
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        assert!(fenced, "SDK room summaries expose their latest event");
        // Read positions and fully-read state synchronize to a second device.
        let other_bob_dir = tempfile::tempdir().unwrap();
        let other_bob = ChatSession::login(
            server.clone(),
            "probe_bob".to_owned(),
            password.clone(),
            other_bob_dir.path().to_str().unwrap().to_owned(),
            secret.clone(),
        )
        .await
        .unwrap();
        other_bob.client.sync_once(settings()).await.unwrap();
        let other_room = other_bob.room(room_id.as_str()).unwrap();
        assert_eq!(other_room.fully_read_event_id().unwrap().as_str(), latest);
        assert_eq!(
            other_room
                .load_user_receipt(
                    ReceiptType::ReadPrivate,
                    &ReceiptThread::Unthreaded,
                    other_bob.client.user_id().unwrap()
                )
                .await
                .unwrap()
                .unwrap()
                .0
                .as_str(),
            latest
        );
        other_bob.shutdown().await;

        // Mark-unread is an independent reminder, including an immediate clear
        // before the previous flag has echoed through sync.
        bob.set_room_unread(room_id.to_string(), true)
            .await
            .unwrap();
        bob.set_room_unread(room_id.to_string(), false)
            .await
            .unwrap();
        bob.client.sync_once(settings()).await.unwrap();
        assert!(!bob_room.is_marked_unread());
        assert_eq!(received.kind, MessageKind::Text);
        alice.client.sync_once(settings()).await.unwrap();
        let accepted = wait_for_message(&alice_timeline, "Encrypted hello from Bloat").await;
        assert_eq!(
            pending.id, accepted.id,
            "server acknowledgement preserves local row identity"
        );

        // Query raw server data to prove the server stored ciphertext.
        let event_id = matrix_sdk::ruma::EventId::parse(received.event_id.unwrap()).unwrap();
        let raw = bob
            .client
            .send(get_room_event::v3::Request::new(room_id.clone(), event_id))
            .await
            .unwrap();
        let raw_json: serde_json::Value = serde_json::from_str(raw.event.json().get()).unwrap();
        assert_eq!(raw_json["type"], "m.room.encrypted");
        assert!(
            !raw.event
                .json()
                .get()
                .contains("Encrypted hello from Bloat")
        );

        tokio::time::timeout(Duration::from_secs(30), async {
            alice
                .client
                .encryption()
                .backups()
                .wait_for_steady_state()
                .await
        })
        .await
        .unwrap()
        .unwrap();
        let recovered_dir = tempfile::tempdir().unwrap();
        let recovered = ChatSession::login(
            server.clone(),
            "probe_alice".to_owned(),
            password.clone(),
            recovered_dir.path().to_str().unwrap().to_owned(),
            secret.clone(),
        )
        .await
        .unwrap();
        recovered.client.sync_once(settings()).await.unwrap();
        let recovered_timeline = Arc::new(
            recovered
                .room(room_id.as_str())
                .unwrap()
                .timeline()
                .await
                .unwrap(),
        );
        *recovered.active_timeline.lock().await = Some(ActiveTimeline {
            thread_root: None,
            subscription_id: 1,
            timeline: recovered_timeline.clone(),
            cancel: CancellationToken::new(),
        });
        recovered.recover_keys(recovery_key).await.unwrap();
        recovered
            .client
            .encryption()
            .backups()
            .download_room_keys_for_room(&room_id)
            .await
            .unwrap();
        recovered_timeline.paginate_backwards(20).await.unwrap();
        let historical = wait_for_message(&recovered_timeline, "Encrypted hello from Bloat").await;
        assert_eq!(historical.kind, MessageKind::Text);
        assert!(recovered.security_status().await.unwrap().verified);
        recovered.shutdown().await;

        // A persisted queue must resume without opening its room first.
        alice.client.send_queue().set_enabled(false).await;
        alice
            .send_text(room_id.to_string(), "Queued before restoring".to_owned())
            .await
            .unwrap();
        let record = alice.session_record().await.unwrap();
        let device_id = record.device_id.clone();
        alice.shutdown().await;
        drop(alice_timeline);
        drop(room);
        drop(alice);

        let restored = ChatSession::restore(server, record.session_json, data_path, secret)
            .await
            .unwrap();
        assert_eq!(
            restored.session_record().await.unwrap().device_id,
            device_id
        );
        restored
            .client
            .send_queue()
            .respawn_tasks_for_rooms_with_unsent_requests()
            .await;
        let mut restored_send_seen = false;
        for _ in 0..40 {
            restored.client.sync_once(settings()).await.unwrap();
            bob.client.sync_once(settings()).await.unwrap();
            let items = bob_timeline.items().await;
            let matching = map_window(items.iter().map(Arc::as_ref))
                .into_iter()
                .filter(|message| message.body == "Queued before restoring")
                .count();
            assert!(
                matching <= 1,
                "restored queue must not create duplicate sends"
            );
            if matching == 1 {
                restored_send_seen = true;
                break;
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
        assert!(
            restored_send_seen,
            "persisted send resumes after restoration"
        );
        let restored_timeline = Arc::new(
            restored
                .room(room_id.as_str())
                .unwrap()
                .timeline()
                .await
                .unwrap(),
        );
        restored_timeline.paginate_backwards(50).await.unwrap();
        let history = wait_for_message(&restored_timeline, "Encrypted hello from Bloat").await;
        assert_eq!(
            history.kind,
            MessageKind::Text,
            "persisted keys decrypt existing history"
        );
        while alerts.try_recv().is_ok() {}
        bob.client
            .notification_settings()
            .await
            .set_room_notification_mode(
                &room_id,
                matrix_sdk::notification_settings::RoomNotificationMode::Mute,
            )
            .await
            .unwrap();
        bob.client.sync_once(settings()).await.unwrap();
        restored
            .send_text(room_id.to_string(), "Muted encrypted probe".to_owned())
            .await
            .unwrap();
        let mut muted_received = false;
        for _ in 0..30 {
            restored.client.sync_once(settings()).await.unwrap();
            bob.client.sync_once(settings()).await.unwrap();
            if map_window(bob_timeline.items().await.iter().map(Arc::as_ref))
                .iter()
                .any(|message| message.body == "Muted encrypted probe")
            {
                muted_received = true;
                break;
            }
            tokio::time::sleep(Duration::from_millis(75)).await;
        }
        assert!(muted_received);
        assert!(
            alerts.try_recv().is_err(),
            "muted rooms must not produce desktop notification events"
        );
        super::action_tests::exercise_actions(
            &restored,
            &bob,
            restored_timeline.clone(),
            bob_timeline.clone(),
        )
        .await;
        restored.shutdown().await;
        bob.shutdown().await;
    }

    async fn wait_for_message(timeline: &Timeline, body: &str) -> TimelineMessage {
        for _ in 0..50 {
            let items = timeline.items().await;
            if let Some(message) = map_window(items.iter().map(Arc::as_ref))
                .into_iter()
                .find(|message| message.body == body)
            {
                return message;
            }
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
        panic!("expected probe message was not present in the timeline");
    }
}
