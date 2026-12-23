use crate::api::{
    calls::{CallMemberState, CallPhase, CallState, ScreenShare, VideoSize},
    types::*,
};
pub trait Wire {
    fn write(&self, out: &mut Vec<u8>);
}
impl Wire for () {
    fn write(&self, _: &mut Vec<u8>) {}
}
macro_rules! number { ($($t:ty),*) => { $(impl Wire for $t { fn write(&self, o: &mut Vec<u8>) { o.extend(self.to_le_bytes()); } })* }; }
number!(u8, u16, u32, u64, i64);
impl Wire for Authenticity {
    fn write(&self, out: &mut Vec<u8>) {
        (*self as u32).write(out);
    }
}
impl Wire for bool {
    fn write(&self, o: &mut Vec<u8>) {
        u32::from(*self).write(o);
    }
}
impl Wire for String {
    fn write(&self, o: &mut Vec<u8>) {
        (self.len() as u32).write(o);
        o.extend(self.as_bytes());
    }
}
impl<T: Wire> Wire for Vec<T> {
    fn write(&self, o: &mut Vec<u8>) {
        (self.len() as u32).write(o);
        for v in self {
            v.write(o);
        }
    }
}
impl<T: Wire> Wire for Option<T> {
    fn write(&self, o: &mut Vec<u8>) {
        match self {
            Some(v) => {
                1u32.write(o);
                v.write(o);
            }
            None => 0u32.write(o),
        }
    }
}
macro_rules! record { ($t:ty, $($f:ident),*) => { impl Wire for $t { fn write(&self,o:&mut Vec<u8>){ $(self.$f.write(o);)* } } }; }
record!(
    AccountSecurity,
    device_id,
    verified,
    recovery,
    backup,
    has_identity,
    can_initialize
);
record!(CoreError, kind, message, retryable);
impl Wire for CallPhase {
    fn write(&self, out: &mut Vec<u8>) {
        (*self as u32).write(out);
    }
}
impl Wire for ScreenShare {
    fn write(&self, out: &mut Vec<u8>) {
        (*self as u32).write(out);
    }
}
record!(
    CallMemberState,
    user_id,
    device_id,
    bloat,
    connected,
    speaking,
    microphone,
    camera,
    screen
);
record!(
    CallState,
    phase,
    microphone,
    camera,
    screen,
    speaking,
    members,
    notice,
    ended_reason
);
record!(VideoSize, width, height, rotation);
record!(
    IncomingNotification,
    room_id,
    event_id,
    room_name,
    sender_id,
    sender_name,
    body,
    timestamp_ms,
    noisy,
    highlighted,
    authenticity,
    thread_root_id
);
record!(RoomChange, revision, room);
record!(
    RoomInvitation,
    id,
    name,
    inviter_id,
    inviter_name,
    encrypted,
    is_direct
);
record!(UnreadThread, root, unread, notifications, mentions);
record!(UnreadThreadTotals, threads, notifications, mentions);
record!(
    RoomSummary,
    id,
    name,
    topic,
    encrypted,
    unread_count,
    notification_count,
    mention_count,
    marked_unread,
    latest_event_id,
    read_event_id,
    fully_read_event_id,
    is_space,
    space_children,
    notification_mode,
    favourite,
    latest_activity_ms,
    avatar,
    unread_threads,
    unread_thread_totals
);
record!(
    RoomUpdate,
    sequence,
    status,
    rooms,
    invitations,
    action_revision,
    send_issues
);
record!(QueuedSend, transaction_id, kind, created_at_ms, preview);
record!(
    RoomSendIssue,
    room_id,
    transaction_id,
    kind,
    created_at_ms,
    reason,
    can_retry,
    retrying,
    review_token,
    waiting_offset,
    waiting_count,
    waiting
);
record!(SessionRecord, homeserver, user_id, device_id, session_json);
record!(VerificationOffer, id, user_id, device_id);
record!(
    ReplyPreview,
    event_id,
    sender_id,
    sender_name,
    body,
    unavailable,
    authenticity,
    image,
    emote
);
record!(
    MessageReaction,
    key,
    count,
    senders,
    selected,
    pending,
    failed
);
record!(MessageReader, user_id, timestamp_ms);
record!(MemberProfile, name, avatar_key);
record!(PendingChange, transaction_id, kind, failed, can_retry);
record!(PollAnswer, id, text, votes, selected);
record!(
    Poll,
    question,
    answers,
    max_selections,
    total_voters,
    closed,
    results_visible,
    can_vote,
    can_end,
    edited
);
record!(
    TimelineMessage,
    id,
    event_id,
    transaction_id,
    sender_id,
    sender_name,
    body,
    timestamp_ms,
    is_own,
    status,
    kind,
    read_by,
    reader_count,
    highlighted,
    notifiable,
    edited,
    reply,
    reactions,
    can_reply,
    can_edit,
    can_redact,
    can_react,
    pending_changes,
    edit_status,
    redaction_status,
    attachment,
    thread_root_id,
    thread_reply_count,
    authenticity,
    poll,
    formatted_body,
    sender_avatar,
    emote,
    deleted_body,
    deleted_formatted_body
);
record!(MessageVersion, body, formatted_body, timestamp_ms);
record!(
    TimelineMembership,
    message_index,
    id,
    user_id,
    name,
    timestamp_ms,
    joined
);
record!(
    TimelineUpdate,
    subscription_id,
    sequence,
    messages,
    read_event_id,
    fully_read_event_id,
    read_start_known,
    membership_changes
);
record!(
    VerificationUpdate,
    stage,
    device_id,
    emoji,
    emoji_labels,
    decimals
);
impl Wire for CoreErrorKind {
    fn write(&self, o: &mut Vec<u8>) {
        (self.clone() as u32).write(o);
    }
}
impl Wire for MessageKind {
    fn write(&self, o: &mut Vec<u8>) {
        (self.clone() as u32).write(o);
    }
}
impl Wire for MessageStatus {
    fn write(&self, o: &mut Vec<u8>) {
        (self.clone() as u32).write(o);
    }
}
impl Wire for SearchIndexStatus {
    fn write(&self, out: &mut Vec<u8>) {
        (*self as u32).write(out);
    }
}
impl Wire for SyncStatus {
    fn write(&self, o: &mut Vec<u8>) {
        (self.clone() as u32).write(o);
    }
}
impl Wire for RoomNotificationMode {
    fn write(&self, out: &mut Vec<u8>) {
        (*self as u32).write(out);
    }
}

record!(
    Attachment,
    name,
    mime,
    size,
    image,
    encrypted,
    transferred,
    total,
    content_revision
);

record!(StickerItem, shortcode, body, url);
record!(StickerPack, id, name, stickers);
record!(StickerCatalog, packs, notices);
record!(MessageLocation, room_id, event_id);
record!(LatestEditPage, event_id, next);

record!(MediaStorageUsage, bytes, known);
record!(
    RoomMediaItem,
    event_id,
    sender_id,
    sender_name,
    timestamp_ms,
    attachment,
    thread_root,
    authenticity
);
record!(
    RoomMediaPage,
    items,
    next_batch,
    scanned,
    missing_keys,
    skipped_items
);
record!(
    AccountDevice,
    id,
    name,
    current,
    trust,
    last_seen_ms,
    last_seen_ip
);
record!(
    CachedSearchResult,
    order_key,
    thread_root,
    room_id,
    room_name,
    event_id,
    sender_id,
    body,
    timestamp_ms,
    authenticity
);
record!(
    CachedSearchBatch,
    results,
    scanned_events,
    scanned_rooms,
    complete,
    limited,
    search_id,
    page,
    pending_events,
    invalidated
);

record!(RoomPerson, id, name, membership);
record!(AccountDevicePage, devices, total, next_cursor);
record!(ReactionParticipant, key, sender_id);
record!(ReactionDetailsPage, participants, total, next_cursor);
record!(
    RoomDirectory,
    name,
    topic,
    encrypted,
    can_invite,
    can_set_name,
    can_set_topic,
    total,
    matched,
    members,
    next_cursor
);

record!(
    ThreadPreview,
    event_id,
    sender_id,
    sender_name,
    body,
    timestamp_ms,
    kind,
    authenticity
);
record!(ThreadReadCounts, unread, mentions);
record!(ThreadSummary, root, latest, reply_count, read_counts);
record!(
    ThreadNameState,
    name,
    can_rename,
    pending_name,
    send_failed,
    error
);
record!(ThreadPage, items, next_batch);

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn media_page_encodes_skipped_items_after_missing_keys() {
        let page = RoomMediaPage {
            items: vec![],
            next_batch: None,
            scanned: 100,
            missing_keys: 3,
            skipped_items: 7,
        };
        let mut bytes = Vec::new();
        page.write(&mut bytes);
        assert_eq!(
            bytes,
            [0, 0, 0, 0, 0, 0, 0, 0, 100, 0, 0, 0, 3, 0, 0, 0, 7, 0, 0, 0]
        );
    }
}
record!(
    RoomPolicy,
    join,
    history,
    edit_join,
    edit_history,
    edit_levels,
    notify_room,
    manage_children,
    pin,
    levels,
    allowed_rooms
);
record!(
    AccountProfile,
    display_name,
    device_name,
    has_avatar,
    managed_account
);
record!(HistoryProgress, pages, events, reached_start, finished);
record!(HistoryMessage, event_id, sender_id, body, timestamp_ms);
record!(
    HistoryExportBatch,
    messages,
    scanned_events,
    finished,
    limited
);
record!(
    MemberActions,
    own,
    ignored,
    membership,
    power_level,
    own_power_level,
    can_kick,
    can_ban,
    can_unban,
    can_set_power
);
record!(
    DiscoveredRoom,
    id,
    name,
    alias,
    topic,
    members,
    joined,
    is_space,
    join_rule,
    join_target
);
record!(RoomDiscoveryPage, rooms, next_batch);
