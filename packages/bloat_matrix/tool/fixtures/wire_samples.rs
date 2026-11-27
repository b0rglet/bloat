// Use the shipping encoders and model declarations directly. This fixture has
// no Cargo dependencies and adds no operation to the public native library.
#![allow(dead_code)]
#[path = "../../rust/src/api/types.rs"]
pub mod types;
mod api {
    pub use crate::types;
}
#[path = "../../rust/src/wire.rs"]
mod wire;
use std::io::{self, Write};
use types::*;
use wire::Wire;

fn main() -> io::Result<()> {
    let mut bytes = Vec::new();
    AccountSecurity {
        device_id: "DEVICE".into(),
        verified: true,
        recovery: "recover".into(),
        backup: "backup".into(),
        has_identity: false,
        can_initialize: true,
    }
    .write(&mut bytes);
    VerificationUpdate {
        stage: "compare".into(),
        device_id: "REMOTE".into(),
        emoji: vec!["🐟".into()],
        emoji_labels: vec!["fish".into()],
        decimals: vec![23, 4567],
    }
    .write(&mut bytes);
    SessionRecord {
        homeserver: "https://example.invalid".into(),
        user_id: "@a:example".into(),
        device_id: "LOCAL".into(),
        session_json: "{}".into(),
    }
    .write(&mut bytes);
    IncomingNotification {
        room_id: "!room:test".into(),
        event_id: "$event".into(),
        room_name: "Room".into(),
        sender_id: "@b:test".into(),
        sender_name: "Bob".into(),
        body: None,
        timestamp_ms: -21,
        noisy: true,
        highlighted: false,
        authenticity: Authenticity::Verified,
        thread_root_id: Some("$root".into()),
    }
    .write(&mut bytes);
    RoomDirectory {
        name: "Directory".into(),
        topic: "Topic".into(),
        encrypted: true,
        can_invite: false,
        can_set_name: true,
        can_set_topic: false,
        total: 500,
        matched: 3,
        members: vec![RoomPerson {
            id: "@c:test".into(),
            name: "C".into(),
            membership: "join".into(),
        }],
        next_cursor: Some("continue".into()),
    }
    .write(&mut bytes);
    RoomUpdate {
        sequence: 11,
        status: SyncStatus::Reconnecting,
        rooms: vec![RoomSummary {
            id: "!summary:test".into(),
            name: "Summary".into(),
            topic: "Topic of the room".into(),
            encrypted: true,
            unread_count: 29,
            notification_count: 17,
            mention_count: 3,
            unread_threads: vec![UnreadThread {
                root: "$unread-root".into(),
                unread: 11,
                notifications: 7,
                mentions: 2,
            }],
            marked_unread: false,
            latest_event_id: Some("$latest".into()),
            latest_activity_ms: Some(8_000_000_001),
            avatar: Some("mxc://test/avatar".into()),
            read_event_id: Some("$read".into()),
            fully_read_event_id: Some("$fully-read".into()),
            is_space: true,
            space_children: vec!["!child-a:test".into(), "!child-b:test".into()],
            notification_mode: Some(RoomNotificationMode::Muted),
            favourite: false,
        }],
        invitations: vec![RoomInvitation {
            id: "!invite:test".into(),
            name: "Invitation".into(),
            inviter_id: "@i:test".into(),
            inviter_name: "Inviter".into(),
            encrypted: false,
            is_direct: true,
        }],
        action_revision: 12,
    }
    .write(&mut bytes);
    Poll {
        question: "Lunch?".into(),
        answers: vec![PollAnswer {
            id: "a".into(),
            text: "Soup".into(),
            votes: 3,
            selected: true,
        }],
        max_selections: 1,
        total_voters: 4,
        closed: true,
        results_visible: true,
        can_vote: false,
        can_end: false,
        edited: true,
    }
    .write(&mut bytes);
    AccountDevicePage {
        devices: vec![AccountDevice {
            id: "PHONE".into(),
            name: "Primary".into(),
            current: false,
            trust: "verified".into(),
            last_seen_ms: Some(9876543210),
            last_seen_ip: None,
        }],
        total: 4,
        next_cursor: Some("devices".into()),
    }
    .write(&mut bytes);
    ReactionDetailsPage {
        participants: vec![ReactionParticipant {
            key: "🐟".into(),
            sender_id: "@p:test".into(),
        }],
        total: 2,
        next_cursor: None,
    }
    .write(&mut bytes);
    RoomMediaPage {
        items: vec![RoomMediaItem {
            event_id: "$media".into(),
            sender_id: "@m:test".into(),
            sender_name: "M".into(),
            timestamp_ms: 456,
            attachment: Attachment {
                name: "photo.png".into(),
                mime: "image/png".into(),
                size: 4000000001,
                image: true,
                encrypted: false,
                transferred: 42,
                total: 789,
                content_revision: "rev".into(),
            },
            thread_root: Some("$media-root".into()),
            authenticity: Authenticity::UnknownDevice,
        }],
        next_batch: Some("images".into()),
        scanned: 71,
        missing_keys: 2,
        skipped_items: 5,
    }
    .write(&mut bytes);
    CachedSearchBatch {
        results: vec![CachedSearchResult {
            order_key: 9000000001,
            thread_root: Some("$original".into()),
            room_id: "!search:test".into(),
            room_name: "Search".into(),
            event_id: "$found".into(),
            sender_id: "@s:test".into(),
            body: "Match".into(),
            timestamp_ms: 99,
            authenticity: Authenticity::UnverifiedIdentity,
        }],
        scanned_events: 501,
        scanned_rooms: 8,
        complete: true,
        limited: false,
        search_id: 9,
        page: 10,
        pending_events: 11,
        invalidated: true,
    }
    .write(&mut bytes);
    ThreadPage {
        items: vec![ThreadSummary {
            root: ThreadPreview {
                event_id: "$thread".into(),
                sender_id: "@t:test".into(),
                sender_name: "T".into(),
                body: "Question".into(),
                timestamp_ms: 101,
                kind: MessageKind::Poll,
                authenticity: Authenticity::Verified,
            },
            latest: None,
            reply_count: 7,
            read_counts: Some(ThreadReadCounts {
                unread: 5,
                mentions: 2,
            }),
        }],
        next_batch: None,
    }
    .write(&mut bytes);
    ThreadNameState {
        name: Some("Thread".into()),
        can_rename: true,
        pending_name: None,
        send_failed: true,
        error: Some("offline".into()),
    }
    .write(&mut bytes);
    AccountProfile {
        display_name: "Ali".into(),
        device_name: "Tablet".into(),
        has_avatar: true,
        managed_account: false,
    }
    .write(&mut bytes);
    MemberActions {
        own: false,
        ignored: true,
        membership: "join".into(),
        power_level: "10".into(),
        own_power_level: "50".into(),
        can_kick: true,
        can_ban: false,
        can_unban: false,
        can_set_power: true,
    }
    .write(&mut bytes);
    RoomDiscoveryPage {
        rooms: vec![DiscoveredRoom {
            id: "!d:test".into(),
            name: "Garden".into(),
            alias: "#garden:test".into(),
            topic: "Plants".into(),
            members: 51,
            joined: false,
            is_space: true,
            join_rule: "restricted".into(),
            join_target: "!d:test?via=test".into(),
        }],
        next_batch: Some("page 2".into()),
    }
    .write(&mut bytes);
    RoomPolicy {
        join: "restricted".into(),
        history: "shared".into(),
        edit_join: true,
        edit_history: false,
        edit_levels: true,
        notify_room: false,
        manage_children: true,
        pin: false,
        levels: vec!["50".into(), "100".into()],
        allowed_rooms: vec!["!space:test".into()],
    }
    .write(&mut bytes);
    HistoryProgress {
        pages: 3,
        events: 52,
        reached_start: true,
        finished: false,
    }
    .write(&mut bytes);
    HistoryExportBatch {
        messages: vec![HistoryMessage {
            event_id: "$history".into(),
            sender_id: "@h:test".into(),
            body: "Snow".into(),
            timestamp_ms: -4100,
        }],
        scanned_events: 9,
        finished: false,
        limited: true,
    }
    .write(&mut bytes);
    PendingChange {
        transaction_id: "txn-135".into(),
        kind: "edit".into(),
        failed: true,
        can_retry: false,
    }
    .write(&mut bytes);
    io::stdout().lock().write_all(&bytes)
}
