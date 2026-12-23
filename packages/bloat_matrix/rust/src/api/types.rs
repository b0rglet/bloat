use std::fmt;

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum CoreErrorKind {
    InvalidInput,
    Authentication,
    Storage,
    Network,
    SessionExpired,
    RoomUnavailable,
    Closed,
}

#[derive(Clone, Debug)]
pub struct CoreError {
    pub kind: CoreErrorKind,
    pub message: String,
    pub retryable: bool,
}

impl CoreError {
    pub(crate) fn invalid(message: &str) -> Self {
        Self::new(CoreErrorKind::InvalidInput, message, false)
    }

    pub(crate) fn new(kind: CoreErrorKind, message: &str, retryable: bool) -> Self {
        Self {
            kind,
            message: message.to_owned(),
            retryable,
        }
    }
    #[cfg(not(any(test, feature = "fixture-diagnostics")))]
    pub(crate) fn record_operation(&self, _operation: u32) {}

    #[cfg(any(test, feature = "fixture-diagnostics"))]
    pub(crate) fn record_operation(&self, operation: u32) {
        let kind = &self.kind;
        let retryable = self.retryable;
        // Opt-in diagnostics are bounded and contain only this enum category.
        // Never print the SDK error, response body, identifiers or input text.
        static EMITTED: std::sync::atomic::AtomicU32 = std::sync::atomic::AtomicU32::new(0);
        if std::env::var("BLOAT_CORE_DIAGNOSTICS").as_deref() == Ok("1")
            && EMITTED.fetch_add(1, std::sync::atomic::Ordering::Relaxed) < 100
        {
            eprintln!("BLOAT_CORE_FAILURE op={operation} kind={kind:?} retryable={retryable}");
        }
    }
}

impl fmt::Display for CoreError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.message)
    }
}

impl std::error::Error for CoreError {}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SearchIndexStatus {
    Ready,
    Indexing,
    Retrying,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum SyncStatus {
    Connecting,
    Online,
    Reconnecting,
    SessionExpired,
    Stopped,
}

#[derive(Clone, Debug)]
pub struct UnreadThread {
    pub root: String,
    pub unread: u64,
    pub notifications: u64,
    pub mentions: u64,
}

/// Every unread thread in a room, including those beyond the bounded list.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct UnreadThreadTotals {
    pub threads: u64,
    pub notifications: u64,
    pub mentions: u64,
}

#[derive(Clone, Debug)]
pub struct RoomSummary {
    pub id: String,
    pub name: String,
    pub topic: String,
    pub encrypted: bool,
    pub unread_count: u32,
    pub notification_count: u32,
    pub mention_count: u32,
    /// At most `MAX_UNREAD_THREADS`, those with mentions or notifications first.
    pub unread_threads: Vec<UnreadThread>,
    pub unread_thread_totals: UnreadThreadTotals,
    pub marked_unread: bool,
    pub latest_event_id: Option<String>,
    pub latest_activity_ms: Option<u64>,
    pub avatar: Option<String>,
    pub read_event_id: Option<String>,
    pub fully_read_event_id: Option<String>,
    pub is_space: bool,
    /// At most `MAX_SPACE_CHILDREN`, joined rooms first.
    pub space_children: Vec<String>,
    pub notification_mode: Option<RoomNotificationMode>,
    pub favourite: bool,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RoomNotificationMode {
    AllMessages,
    MentionsAndKeywords,
    Muted,
}

#[derive(Clone, Debug)]
pub struct RoomUpdate {
    /// None means queue storage was unavailable. Keep the previous indicators.
    pub send_issues: Option<Vec<RoomSendIssue>>,
    pub sequence: u32,
    pub status: SyncStatus,
    pub rooms: Vec<RoomSummary>,
    pub invitations: Vec<RoomInvitation>,
    pub action_revision: u32,
}

#[derive(Clone, Debug)]
pub struct RoomInvitation {
    pub id: String,
    pub name: String,
    pub inviter_id: String,
    pub inviter_name: String,
    pub encrypted: bool,
    pub is_direct: bool,
}

#[derive(Clone, Debug)]
pub struct RoomChange {
    pub revision: u32,
    pub room: Option<RoomSummary>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum MessageStatus {
    Pending,
    Sent,
    Failed,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum MessageKind {
    Text,
    MissingKeys,
    Redacted,
    Unsupported,
    Poll,
    Sticker,
}

/// One sticker from an image pack. `url` is a plain `mxc://` URI; packs never
/// carry encrypted media.
#[derive(Clone, Debug)]
pub struct StickerItem {
    pub shortcode: String,
    pub body: String,
    pub url: String,
}

/// An image pack with at least one sticker. `id` is opaque to Dart and is
/// resolved again from synced state when sending.
#[derive(Clone, Debug)]
pub struct StickerPack {
    pub id: String,
    pub name: String,
    pub stickers: Vec<StickerItem>,
}

/// Every pack offered in a room, plus readable reasons for sources that
/// could not be loaded (such as an unreachable sticker widget).
#[derive(Clone, Debug)]
pub struct StickerCatalog {
    pub packs: Vec<StickerPack>,
    pub notices: Vec<String>,
}

#[derive(Clone, Debug)]
pub struct PollAnswer {
    pub id: String,
    pub text: String,
    pub votes: u32,
    pub selected: bool,
}

/// SDK-derived totals. Undisclosed open polls expose only our own selections.
#[derive(Clone, Debug)]
pub struct Poll {
    pub question: String,
    pub answers: Vec<PollAnswer>,
    pub max_selections: u32,
    pub total_voters: u32,
    pub closed: bool,
    pub results_visible: bool,
    pub can_vote: bool,
    pub can_end: bool,
    pub edited: bool,
}

/// SDK authenticity, independent of the room-level encryption indicator.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u32)]
pub enum Authenticity {
    Unknown,
    Verified,
    SentInClear,
    AuthenticityNotGuaranteed,
    UnknownDevice,
    UnsignedDevice,
    UnverifiedIdentity,
    VerificationViolation,
    MismatchedSender,
}

#[derive(Clone, Debug)]
pub struct ReplyPreview {
    pub image: Option<Attachment>,
    pub event_id: String,
    pub sender_id: String,
    pub sender_name: String,
    pub body: String,
    pub unavailable: bool,
    pub authenticity: Authenticity,
    /// The quoted message is an action (`m.emote`), as written with /me.
    pub emote: bool,
}

#[derive(Clone, Debug)]
pub struct MessageReaction {
    pub key: String,
    pub count: u32,
    pub senders: Vec<String>,
    pub selected: bool,
    pub pending: bool,
    pub failed: bool,
}

#[derive(Clone, Debug)]
pub struct QueuedSend {
    pub transaction_id: String,
    pub kind: String,
    pub created_at_ms: Option<u64>,
    pub preview: String,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SendRecoveryAction {
    Retry,
    Discard,
    CancelWaiting,
}

/// No previews in room updates. Only explicit room recovery requests
/// include a bounded page of later items for review.
#[derive(Clone, Debug)]
pub struct RoomSendIssue {
    pub room_id: String,
    pub transaction_id: String,
    pub kind: String,
    pub created_at_ms: Option<u64>,
    pub reason: String,
    pub can_retry: bool,
    pub retrying: bool,
    /// Present only on a user-initiated review. Covers all pages.
    pub review_token: Option<String>,
    pub waiting_offset: u32,
    pub waiting_count: u32,
    pub waiting: Vec<QueuedSend>,
}

#[derive(Clone, Debug)]
pub struct PendingChange {
    pub transaction_id: String,
    pub kind: String,
    pub failed: bool,
    pub can_retry: bool,
}

#[derive(Clone, Debug)]
pub struct MessageReader {
    pub user_id: String,
    pub timestamp_ms: Option<u64>,
}

#[derive(Clone, Debug)]
pub struct MemberProfile {
    pub name: String,
    pub avatar_key: Option<String>,
}

#[derive(Clone, Debug)]
pub struct TimelineMessage {
    pub sender_avatar: Option<String>,
    pub poll: Option<Poll>,
    pub id: String,
    pub event_id: Option<String>,
    pub transaction_id: Option<String>,
    pub sender_id: String,
    pub sender_name: String,
    pub body: String,
    pub formatted_body: Option<String>,
    pub timestamp_ms: i64,
    pub is_own: bool,
    pub status: MessageStatus,
    pub kind: MessageKind,
    /// At most `MAX_READERS`; `reader_count` counts every reader.
    pub read_by: Vec<MessageReader>,
    pub reader_count: u32,
    pub highlighted: bool,
    pub notifiable: bool,
    pub edited: bool,
    pub reply: Option<ReplyPreview>,
    pub reactions: Vec<MessageReaction>,
    pub can_reply: bool,
    pub can_edit: bool,
    pub can_redact: bool,
    pub can_react: bool,
    pub pending_changes: Vec<PendingChange>,
    pub edit_status: Option<MessageStatus>,
    pub redaction_status: Option<MessageStatus>,
    pub attachment: Option<Attachment>,
    pub thread_root_id: Option<String>,
    pub thread_reply_count: u32,
    pub authenticity: Authenticity,
    /// An action (`m.emote`), as written with /me or /slap.
    pub emote: bool,
    /// What a removed message showed, kept on this device while the user
    /// asks to see deleted messages: plain text and optional HTML.
    pub deleted_body: Option<String>,
    pub deleted_formatted_body: Option<String>,
}

/// One version of an edited message, oldest first: the original, then each
/// edit by its sender.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct MessageVersion {
    pub body: String,
    pub formatted_body: Option<String>,
    pub timestamp_ms: u64,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct VerificationOffer {
    pub id: String,
    pub user_id: String,
    pub device_id: String,
}

/// A display-only room notice. The index counts preceding messages in this
/// snapshot, preserving SDK order even when timestamps match or run backwards.
#[derive(Clone, Debug)]
pub struct TimelineMembership {
    pub message_index: u32,
    pub id: String,
    pub user_id: String,
    pub name: String,
    pub timestamp_ms: i64,
    pub joined: bool,
}

/// Each update is a complete, bounded view, so a consumer can safely resynchronize.
#[derive(Clone, Debug)]
pub struct TimelineUpdate {
    pub subscription_id: u32,
    pub sequence: u32,
    pub messages: Vec<TimelineMessage>,
    pub read_event_id: Option<String>,
    pub fully_read_event_id: Option<String>,
    pub read_start_known: bool,
    pub membership_changes: Vec<TimelineMembership>,
}

// Deliberately no Debug implementation: this contains an access token.
pub struct SessionRecord {
    pub homeserver: String,
    pub user_id: String,
    pub device_id: String,
    pub session_json: String,
}

#[derive(Clone, Debug)]
pub struct IncomingNotification {
    pub room_id: String,
    pub event_id: String,
    pub room_name: String,
    pub sender_id: String,
    pub sender_name: String,
    pub body: Option<String>,
    pub timestamp_ms: i64,
    pub noisy: bool,
    pub highlighted: bool,
    pub authenticity: Authenticity,
    pub thread_root_id: Option<String>,
}

#[derive(Clone, Debug)]
pub struct AccountSecurity {
    pub device_id: String,
    pub verified: bool,
    pub recovery: String,
    pub backup: String,
    pub has_identity: bool,
    pub can_initialize: bool,
}

#[derive(Clone, Debug)]
pub struct VerificationUpdate {
    pub stage: String,
    pub device_id: String,
    pub emoji: Vec<String>,
    pub emoji_labels: Vec<String>,
    pub decimals: Vec<u16>,
}

#[derive(Clone, Debug)]
pub struct Attachment {
    pub name: String,
    pub mime: String,
    pub size: u64,
    pub image: bool,
    pub encrypted: bool,
    pub transferred: u64,
    pub total: u64,
    pub content_revision: String,
}

#[derive(Clone, Debug)]
pub struct RoomMediaItem {
    pub event_id: String,
    pub sender_id: String,
    pub sender_name: String,
    pub timestamp_ms: i64,
    pub attachment: Attachment,
    pub thread_root: Option<String>,
    pub authenticity: Authenticity,
}

#[derive(Clone, Debug)]
pub struct RoomMediaPage {
    pub items: Vec<RoomMediaItem>,
    pub next_batch: Option<String>,
    pub scanned: u32,
    pub missing_keys: u32,
    pub skipped_items: u32,
}

/// A resolved room or event permalink. Resolution never joins the room.
#[derive(Clone, Debug)]
pub struct LatestEditPage {
    pub event_id: Option<String>,
    pub next: Option<String>,
}

#[derive(Clone, Debug)]
pub struct MessageLocation {
    pub room_id: String,
    pub event_id: Option<String>,
}

#[derive(Clone, Debug)]
pub struct MediaStorageUsage {
    pub bytes: u64,
    pub known: bool,
}
#[derive(Clone, Debug)]
pub struct AccountDevice {
    pub id: String,
    pub name: String,
    pub current: bool,
    pub trust: String,
    pub last_seen_ms: Option<i64>,
    pub last_seen_ip: Option<String>,
}
#[derive(Clone, Debug)]
pub struct AccountDevicePage {
    pub devices: Vec<AccountDevice>,
    pub total: u32,
    pub next_cursor: Option<String>,
}
#[derive(Clone, Debug)]
pub struct ReactionParticipant {
    pub key: String,
    pub sender_id: String,
}
#[derive(Clone, Debug)]
pub struct ReactionDetailsPage {
    pub participants: Vec<ReactionParticipant>,
    pub total: u32,
    pub next_cursor: Option<String>,
}
#[derive(Clone, Debug)]
pub struct CachedSearchResult {
    pub order_key: u64,
    pub thread_root: Option<String>,
    pub room_id: String,
    pub room_name: String,
    pub event_id: String,
    pub sender_id: String,
    pub body: String,
    pub timestamp_ms: i64,
    pub authenticity: Authenticity,
}
#[derive(Clone, Debug)]
pub struct CachedSearchBatch {
    pub results: Vec<CachedSearchResult>,
    pub scanned_events: u64,
    pub scanned_rooms: u32,
    pub complete: bool,
    pub limited: bool,
    pub search_id: u32,
    pub page: u32,
    pub pending_events: u64,
    pub invalidated: bool,
}

#[derive(Clone, Debug)]
pub struct RoomPerson {
    pub id: String,
    pub name: String,
    pub membership: String,
}
#[derive(Clone, Debug)]
pub struct RoomDirectory {
    pub name: String,
    pub topic: String,
    pub encrypted: bool,
    pub can_invite: bool,
    pub can_set_name: bool,
    pub can_set_topic: bool,
    pub total: u32,
    pub matched: u32,
    pub members: Vec<RoomPerson>,
    pub next_cursor: Option<String>,
}

/// Bounded, SDK-decrypted thread directory previews. No send authority.
#[derive(Clone, Debug)]
pub struct ThreadPreview {
    pub event_id: String,
    pub sender_id: String,
    pub sender_name: String,
    pub body: String,
    pub timestamp_ms: i64,
    pub kind: MessageKind,
    pub authenticity: Authenticity,
}
#[derive(Clone, Debug)]
pub struct ThreadReadCounts {
    pub unread: u64,
    pub mentions: u64,
}
#[derive(Clone, Debug)]
pub struct ThreadSummary {
    pub root: ThreadPreview,
    pub latest: Option<ThreadPreview>,
    pub reply_count: u32,
    pub read_counts: Option<ThreadReadCounts>,
}
#[derive(Clone, Debug)]
pub struct ThreadPage {
    pub items: Vec<ThreadSummary>,
    pub next_batch: Option<String>,
}
#[derive(Clone, Debug, PartialEq)]
pub struct ThreadNameState {
    pub name: Option<String>,
    pub can_rename: bool,
    pub pending_name: Option<String>,
    pub send_failed: bool,
    pub error: Option<String>,
}

pub struct RoomPolicy {
    pub join: String,
    pub history: String,
    pub edit_join: bool,
    pub edit_history: bool,
    pub edit_levels: bool,
    pub notify_room: bool,
    pub manage_children: bool,
    pub pin: bool,
    pub levels: Vec<String>,
    pub allowed_rooms: Vec<String>,
}

pub struct AccountProfile {
    pub display_name: String,
    pub device_name: String,
    pub has_avatar: bool,
    pub managed_account: bool,
}

pub struct HistoryProgress {
    pub pages: u32,
    pub events: u32,
    pub reached_start: bool,
    pub finished: bool,
}

pub struct HistoryMessage {
    pub event_id: String,
    pub sender_id: String,
    pub body: String,
    pub timestamp_ms: i64,
}

pub struct HistoryExportBatch {
    pub messages: Vec<HistoryMessage>,
    pub scanned_events: u32,
    pub finished: bool,
    pub limited: bool,
}

pub struct MemberActions {
    pub own: bool,
    pub ignored: bool,
    pub membership: String,
    pub power_level: String,
    pub own_power_level: String,
    pub can_kick: bool,
    pub can_ban: bool,
    pub can_unban: bool,
    pub can_set_power: bool,
}

pub struct DiscoveredRoom {
    pub id: String,
    pub name: String,
    pub alias: String,
    pub topic: String,
    pub members: u32,
    pub joined: bool,
    pub is_space: bool,
    pub join_rule: String,
    pub join_target: String,
}

pub struct RoomDiscoveryPage {
    pub rooms: Vec<DiscoveredRoom>,
    pub next_batch: Option<String>,
}
