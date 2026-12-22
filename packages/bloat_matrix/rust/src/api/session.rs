use std::{
    collections::HashMap,
    path::Path,
    sync::{
        Arc,
        atomic::{AtomicBool, AtomicU32, Ordering},
    },
    time::Duration,
};

use futures_util::{FutureExt, StreamExt};
use matrix_sdk::{
    Client, RoomState,
    config::SyncSettings,
    ruma::{RoomId, api::error::ErrorKind},
};
use matrix_sdk_ui::timeline::{
    RoomExt, Timeline, TimelineEventFocusThreadMode, TimelineFocus, TimelineItem,
    TimelineReadReceiptTracking,
};
use tokio::sync::{Mutex, Notify, broadcast};
use tokio_util::sync::CancellationToken;
use zeroize::Zeroizing;

use super::client_setup::{build_client, validate_restore_account, validate_restore_store};
use super::presentation::map_window_for_user;
use super::runtime_value::RuntimeValue;
use super::timeline_cache::{MAX_LIVE_CAPACITY, TimelineCache};
use super::types::*;
use crate::ffi::StreamSink;

/// The name a new sign-in gives this device on the homeserver. Each native
/// library is built for one platform, so the build target decides it.
pub(crate) const DEVICE_DISPLAY_NAME: &str = if cfg!(target_os = "android") {
    "Bloat for Android"
} else if cfg!(target_os = "ios") {
    "Bloat for iOS"
} else {
    "Bloat desktop"
};

#[cfg(test)]
mod action_tests;
#[cfg(test)]
mod bounded_lists_tests;
#[cfg(test)]
mod login_tests;
#[cfg(test)]
mod process_tests;
#[cfg(test)]
mod push_alert_order_tests;
#[cfg(test)]
mod read_state_tests;
#[cfg(test)]
mod room_avatar_tests;
#[cfg(test)]
mod room_leave_tests;
#[cfg(test)]
mod room_notifications_tests;
#[cfg(test)]
mod shutdown_tests;
#[cfg(test)]
mod sticker_thumbnail_tests;
#[cfg(test)]
mod tests;
#[cfg(test)]
mod timeline_cache_measurement;

pub struct ChatSession {
    pub(super) verification_inbox: Arc<super::verification_inbox::VerificationInbox>,
    pub(super) client: RuntimeValue<Client>,
    pub(super) room_notifications: Arc<RuntimeValue<super::room_notifications::RoomNotifications>>,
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
    pub(super) sticker_previews: Mutex<super::stickers::StickerPreviewIndex>,
    pub(super) room_changes: Arc<Notify>,
    pub(super) search_status: tokio::sync::watch::Sender<SearchIndexStatus>,
    pub(super) action_revision: Arc<AtomicU32>,
    pub(super) read_updates: Arc<Mutex<()>>,
    pub(super) security_changes: Arc<Mutex<()>>,
    queue_lifecycle: Arc<Mutex<()>>,
    shutdown_refresh: Mutex<Option<matrix_sdk::authentication::SessionRefreshGuard>>,
    pub(super) dm_creations: Arc<Mutex<HashMap<String, matrix_sdk::ruma::OwnedRoomId>>>,
    pub(super) room_locks: Arc<Mutex<HashMap<String, Arc<Mutex<()>>>>>,
    pub(super) search_requests: std::sync::Mutex<HashMap<u32, Arc<tokio::sync::Semaphore>>>,
    pub(super) next_search_id: AtomicU32,
    /// Joined calls, left before signing out or closing.
    pub(super) calls: Arc<super::calls::CallRegistry>,
    /// Makes shutdown report the store-close failure that only a Windows
    /// SQLite handle released late can cause, on every test host.
    #[cfg(test)]
    fail_store_close: AtomicBool,
}

pub(super) struct ActiveTimeline {
    subscription_id: u32,
    pub(super) timeline: Arc<Timeline>,
    pub(super) thread_root: Option<String>,
    cancel: CancellationToken,
}

/// Replies one thread history request shows, and the SDK steps it may take for
/// them. A step can be a single stored reply, or a server page of a thread's
/// reactions and edits. Each step's replies are shown as it completes.
const THREAD_PAGE_REPLIES: usize = 40;
const THREAD_PAGE_STEPS: usize = 40;

/// Rows a timeline window shows: messages, not hidden events or thread names.
fn visible_messages<'a>(items: impl Iterator<Item = &'a Arc<TimelineItem>>) -> usize {
    items
        .filter_map(|item| item.as_event())
        .filter(|event| {
            !super::thread_names::is_name_item(event)
                && super::presentation::message_body(event.content()).is_some()
        })
        .count()
}

#[cfg(test)]
impl ChatSession {
    /// Makes `timeline` the active one, as watching it would.
    pub(super) async fn activate_for_test(
        &self,
        subscription_id: u32,
        timeline: Arc<Timeline>,
        thread_root: Option<String>,
    ) {
        *self.active_timeline.lock().await = Some(ActiveTimeline {
            subscription_id,
            timeline,
            thread_root,
            cancel: self.stop.child_token(),
        });
    }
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

/// A user whose power level allows redacting other people's events may remove
/// any sent message the sender could remove, stickers and attachments included.
fn allow_moderator_removal(messages: &mut [TimelineMessage]) {
    for message in messages {
        if message.event_id.is_some() && super::presentation::removable_kind(&message.kind) {
            message.can_redact = true;
        }
    }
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
            .initial_device_display_name(DEVICE_DISPLAY_NAME)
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
        let sync = self.sync_rooms(|update| {
            let sink = &sink;
            async move { sink.add(update).await.is_ok() }
        });
        // The sync subscription owns this local work. Dropping or replacing
        // the subscription also stops maintenance, including while offline.
        tokio::select! {
            biased;
            result = sync => result,
            () = self.maintain_search_index() => Ok(()),
        }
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
        let thread_changes = self
            .client
            .local_thread_store()
            .map(|store| store.unread_thread_changes())
            .unwrap_or_default();
        let mut info_open = true;
        let mut send_errors = self.client.send_queue().subscribe_errors();
        let mut retry_sends_after = None;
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
                    error = send_errors.recv() => match error {
                        Ok(error) if error.is_recoverable => { retry_sends_after.get_or_insert_with(|| tokio::time::Instant::now() + Duration::from_secs(30)); }
                        Err(broadcast::error::RecvError::Lagged(_)) => { retry_sends_after.get_or_insert_with(|| tokio::time::Instant::now() + Duration::from_secs(30)); }
                        Err(broadcast::error::RecvError::Closed) => break 'sync,
                        Ok(_) => {}
                    },
                    update = room_info.recv(), if info_open => {
                        if matches!(update, Err(broadcast::error::RecvError::Closed)) { info_open = false; continue; }
                        if !metadata_dirty {
                            metadata_refresh.as_mut().reset(tokio::time::Instant::now() + Duration::from_millis(50));
                        }
                        metadata_dirty = true;
                    }
                    _ = thread_changes.notified() => {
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
                    if status == SyncStatus::Reconnecting
                        || retry_sends_after.is_some_and(|time| tokio::time::Instant::now() >= time)
                    {
                        if !self.resume_queue().await {
                            break;
                        }
                        retry_sends_after = None;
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
        #[cfg(not(any(test, feature = "fixture-diagnostics")))]
        let trace: Option<std::time::Instant> = None;
        #[cfg(any(test, feature = "fixture-diagnostics"))]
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
        let is_room = thread_root.is_none();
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
        let mut keep_deleted = self.client.subscribe_keep_redacted_content();
        loop {
            let mut messages =
                map_window_for_user(items.iter().map(Arc::as_ref), self.client.user_id());
            if room
                .power_levels()
                .await
                .ok()
                .is_some_and(|levels| levels.user_can_redact_event_of_other(room.own_user_id()))
            {
                allow_moderator_removal(&mut messages);
            }
            super::message_history::attach_kept(&self.client, &room, &mut messages).await;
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
                message.poll.is_some()
                    || message.edit_status.is_some()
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
            let membership_changes = if is_room {
                super::presentation::membership_changes(items.iter().map(Arc::as_ref), &messages)
            } else {
                Vec::new()
            };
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
                    membership_changes,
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
                // Show or hide what removed messages showed.
                _ = keep_deleted.next() => {},
                changes = updates.next() => {
                    let Some(changes) = changes else { break };
                    for change in changes { change.apply(&mut items); }
                    // Fold in changes that have already arrived, such as the
                    // rest of a history page or a sync's decryptions: each
                    // snapshot reprojects and resends the whole window.
                    let mut ended = false;
                    loop {
                        match updates.next().now_or_never() {
                            Some(Some(more)) => {
                                for change in more { change.apply(&mut items); }
                            }
                            Some(None) => { ended = true; break; }
                            None => break,
                        }
                    }
                    if ended { break; }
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
        let (timeline, thread) = {
            let active = self.active_timeline.lock().await;
            active
                .as_ref()
                .filter(|current| current.subscription_id == subscription_id)
                .map(|current| (current.timeline.clone(), current.thread_root.is_some()))
        }
        .ok_or_else(|| {
            CoreError::new(
                CoreErrorKind::RoomUnavailable,
                "The room selection changed.",
                false,
            )
        })?;
        let failed = |_| {
            CoreError::new(
                CoreErrorKind::Network,
                "Could not load earlier messages. Try again when connected.",
                true,
            )
        };
        if !thread {
            return timeline.paginate_backwards(50).await.map_err(failed);
        }
        // A room timeline pages until it has the events asked for; a thread
        // takes one step per call: one stored chunk, which can hold a single
        // reply, or one server page, mostly of reactions and edits. Step until
        // a page of replies is visible, so one request shows them.
        let target = visible_messages(timeline.items().await.iter()) + THREAD_PAGE_REPLIES;
        for _ in 0..THREAD_PAGE_STEPS {
            if timeline.paginate_backwards(50).await.map_err(failed)? {
                return Ok(true);
            }
            // Stop for a thread that was closed or replaced meanwhile.
            let current = self
                .active_timeline
                .lock()
                .await
                .as_ref()
                .is_some_and(|active| active.subscription_id == subscription_id);
            if !current || visible_messages(timeline.items().await.iter()) >= target {
                break;
            }
        }
        Ok(false)
    }

    /// Keeps up to `rooms` live room timelines ready, most recently used
    /// first, so returning to one shows the history already paged in at once.
    /// Each keeps its room's SDK event cache subscribed, so that history also
    /// stays in memory rather than being trimmed to the latest events.
    pub async fn set_warm_rooms(&self, rooms: u32) -> Result<(), CoreError> {
        self.ensure_open()?;
        let rooms = usize::try_from(rooms).unwrap_or(usize::MAX);
        if !(1..=MAX_LIVE_CAPACITY).contains(&rooms) {
            return Err(CoreError::invalid(
                "Keep between 1 and 64 conversations ready.",
            ));
        }
        self.recent_timelines.lock().await.set_live_capacity(rooms);
        Ok(())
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
            .send(
                super::room_directory::composed_content(&room, body, true)
                    .await?
                    .into(),
            )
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
        // While the token still works, so others stop seeing this device in
        // a call.
        self.calls.leave_all().await;
        if let Err(error) = self.client.logout().await
            && !session_token_is_invalid(&error)
        {
            return Err(CoreError::new(
                CoreErrorKind::Network,
                "Could not sign out on the server. Your session has been kept; reconnect and try again.",
                true,
            ));
        }
        // What removed messages said stays on this device only while signed
        // in, so it is not left in a store kept as archived history.
        // Best effort: signing out goes ahead, and an archive erases it again
        // when opened.
        if let Some(store) = self.client.local_thread_store() {
            let _ = store.forget_kept_redactions().await;
        }
        // The access token is revoked from here on, so the account is signed
        // out whatever becomes of the local store. On Windows the shutdown can
        // report a store handle that was not released in time. Returning that
        // would make the caller keep, and save again, a session whose token no
        // longer works. The handle is released when the session is disposed.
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
            self.resume_room_queue(&queue).await?;
        } else {
            return Err(CoreError::new(
                CoreErrorKind::InvalidInput,
                "Cancel this queued change and try the action again.",
                false,
            ));
        }
        Ok(())
    }

    pub(super) async fn resume_room_queue(
        &self,
        queue: &matrix_sdk::send_queue::RoomSendQueue,
    ) -> Result<(), CoreError> {
        let _lifecycle = self.queue_lifecycle.lock().await;
        self.ensure_open()?;
        if self.client.send_queue().is_enabled() {
            queue.set_enabled(true);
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
        // Final handle release has no caller to receive a cleanup error.
        let _ = self.try_shutdown().await;
    }

    pub async fn try_shutdown(&self) -> Result<(), CoreError> {
        if !self.view_only {
            self.calls.leave_all().await;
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
        if !self.view_only {
            self.client.close_local_search().await;
            // Windows enforces sharing locks on the SQLite files. Background
            // SDK references may outlive this session even after sync stops.
            #[cfg(windows)]
            self.client.pause().await.map_err(|_| {
                CoreError::new(
                    CoreErrorKind::Storage,
                    "Could not close the account store.",
                    true,
                )
            })?;
            #[cfg(test)]
            if self.fail_store_close.load(Ordering::SeqCst) {
                return Err(CoreError::new(
                    CoreErrorKind::Storage,
                    "Could not close the account store.",
                    true,
                ));
            }
        }
        Ok(())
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
            room_notifications: Arc::new(RuntimeValue::new(Default::default())),
            stop: CancellationToken::new(),
            view_only: false,
            view_slots: Arc::new(AtomicU32::new(0)),
            view_released: AtomicBool::new(false),
            sync_running: AtomicBool::new(false),
            timeline_generation: AtomicU32::new(0),
            active_timeline: Mutex::new(None),
            recent_timelines: Mutex::new(TimelineCache::default()),
            sticker_previews: Mutex::default(),
            room_changes: Arc::new(Notify::new()),
            search_status: tokio::sync::watch::Sender::new(SearchIndexStatus::Ready),
            action_revision: Arc::new(AtomicU32::new(0)),
            read_updates: Arc::new(Mutex::new(())),
            security_changes: Arc::new(Mutex::new(())),
            queue_lifecycle: Arc::new(Mutex::new(())),
            shutdown_refresh: Mutex::new(None),
            dm_creations: Arc::new(Mutex::new(HashMap::new())),
            room_locks: Arc::new(Mutex::new(HashMap::new())),
            search_requests: std::sync::Mutex::new(HashMap::new()),
            next_search_id: AtomicU32::new(1),
            calls: Default::default(),
            #[cfg(test)]
            fail_store_close: AtomicBool::new(false),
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
            room_notifications: self.room_notifications.clone(),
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
            sticker_previews: Mutex::default(),
            room_changes: self.room_changes.clone(),
            search_status: self.search_status.clone(),
            action_revision: self.action_revision.clone(),
            read_updates: self.read_updates.clone(),
            security_changes: self.security_changes.clone(),
            queue_lifecycle: self.queue_lifecycle.clone(),
            shutdown_refresh: Mutex::new(None),
            dm_creations: self.dm_creations.clone(),
            room_locks: self.room_locks.clone(),
            search_requests: std::sync::Mutex::new(HashMap::new()),
            next_search_id: AtomicU32::new(1),
            calls: self.calls.clone(),
            #[cfg(test)]
            fail_store_close: AtomicBool::new(false),
        })
    }

    fn release_view_slot(&self) {
        if self.view_only && !self.view_released.swap(true, Ordering::SeqCst) {
            self.view_slots.fetch_sub(1, Ordering::SeqCst);
        }
    }

    pub(crate) fn allows_operation(&self, op: u32) -> bool {
        !self.view_only
            || matches!(op, 5..=10 | 26..=29 | 34..=37 | 43..=45 | 70..=71 | 81 | 88 | 94..=96 | 172 | 180 | 184 | 194 | 216 | 219..=221)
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
        let settings = self
            .room_notifications
            .load(&self.client)
            .await
            .ok()
            .flatten();
        for room in self.client.joined_rooms() {
            let mode = super::room_notifications::mode(&room, settings.as_ref()).await;
            rooms.push(super::rooms::summary(&room, mode).await);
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
