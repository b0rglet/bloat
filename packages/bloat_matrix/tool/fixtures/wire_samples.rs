// Use the shipping encoders and model declarations directly. This fixture has
// no Cargo dependencies and adds no operation to the public native library.
#![allow(dead_code)]
#[path = "../../rust/src/api/calls/state.rs"]
pub mod call_state;
#[path = "../../rust/src/api/types.rs"]
pub mod types;
mod api {
    pub use crate::types;
    pub mod calls {
        pub use crate::call_state::*;
    }
}
#[path = "../../rust/src/wire.rs"]
mod wire;
use call_state::*;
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
    let mut rooms = RoomUpdate {
        send_issues: Some(vec![RoomSendIssue {
            room_id: "!blocked:test".into(),
            transaction_id: "upload".into(),
            kind: "attachment".into(),
            created_at_ms: Some(1_700_000_000_000),
            reason: "Upload failed (HTTP 413).".into(),
            can_retry: true,
            retrying: false,
            review_token: None,
            waiting_offset: 0,
            waiting_count: 3,
            waiting: vec![],
        }]),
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
            unread_thread_totals: UnreadThreadTotals {
                threads: 1_001,
                notifications: 0x0102_0304_0506_0708,
                mentions: 9,
            },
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
    };
    rooms.write(&mut bytes);
    rooms.send_issues = None;
    rooms.write(&mut bytes);
    rooms.send_issues = Some(vec![]);
    rooms.write(&mut bytes);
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
    RoomSendIssue {
        room_id: "!blocked:test".into(),
        transaction_id: "upload".into(),
        kind: "attachment".into(),
        created_at_ms: None,
        reason: "Upload failed (HTTP 413).".into(),
        can_retry: true,
        retrying: false,
        review_token: Some("revision".into()),
        waiting_offset: 50,
        waiting_count: 51,
        waiting: vec![QueuedSend {
            transaction_id: "later".into(),
            kind: "message".into(),
            created_at_ms: None,
            preview: "Review ☕".into(),
        }],
    }
    .write(&mut bytes);
    PendingChange {
        transaction_id: "txn-135".into(),
        kind: "edit".into(),
        failed: true,
        can_retry: false,
    }
    .write(&mut bytes);
    StickerCatalog {
        packs: vec![
            StickerPack {
                id: "pack-a".into(),
                name: "Animals".into(),
                stickers: vec![
                    StickerItem {
                        shortcode: "cat".into(),
                        body: "A cat".into(),
                        url: "mxc://test/cat".into(),
                    },
                    StickerItem {
                        shortcode: "dog".into(),
                        body: "A dog".into(),
                        url: "mxc://test/dog".into(),
                    },
                ],
            },
            StickerPack {
                id: "pack-b".into(),
                name: "Plants".into(),
                stickers: vec![StickerItem {
                    shortcode: "fern".into(),
                    body: "Fern".into(),
                    url: "mxc://test/fern".into(),
                }],
            },
        ],
        notices: vec!["Widget unreachable".into()],
    }
    .write(&mut bytes);
    TimelineUpdate {
        subscription_id: 21,
        sequence: 22,
        messages: vec![
            TimelineMessage {
                id: "item-1".into(),
                event_id: Some("$sticker".into()),
                transaction_id: Some("txn-sticker".into()),
                sender_id: "@u:test".into(),
                sender_name: "U".into(),
                body: "A cat".into(),
                timestamp_ms: -7,
                is_own: true,
                status: MessageStatus::Failed,
                kind: MessageKind::Sticker,
                read_by: vec![
                    MessageReader {
                        user_id: "@r1:test".into(),
                        timestamp_ms: Some(0x0102_0304_0506_0708),
                    },
                    MessageReader {
                        user_id: "@r2:test".into(),
                        timestamp_ms: None,
                    },
                ],
                reader_count: 65,
                highlighted: true,
                notifiable: false,
                edited: true,
                reply: Some(ReplyPreview {
                    event_id: "$parent".into(),
                    sender_id: "@q:test".into(),
                    sender_name: "Q".into(),
                    body: "Parent".into(),
                    unavailable: false,
                    authenticity: Authenticity::SentInClear,
                    image: Some(Attachment {
                        name: "reply.jpg".into(),
                        mime: "image/jpeg".into(),
                        size: 2048,
                        image: true,
                        encrypted: true,
                        transferred: 1,
                        total: 2048,
                        content_revision: "reply-rev".into(),
                    }),
                    emote: true,
                }),
                reactions: vec![MessageReaction {
                    key: "👍".into(),
                    count: 3,
                    senders: vec!["@x:test".into(), "@y:test".into()],
                    selected: true,
                    pending: false,
                    failed: true,
                }],
                can_reply: true,
                can_edit: false,
                can_redact: true,
                can_react: false,
                pending_changes: vec![PendingChange {
                    transaction_id: "txn-react".into(),
                    kind: "reaction".into(),
                    failed: false,
                    can_retry: true,
                }],
                edit_status: Some(MessageStatus::Pending),
                redaction_status: Some(MessageStatus::Sent),
                attachment: Some(Attachment {
                    name: "cat.webp".into(),
                    mime: "image/webp".into(),
                    size: 6_000_000_001,
                    image: true,
                    encrypted: false,
                    transferred: 5,
                    total: 6,
                    content_revision: "sticker-rev".into(),
                }),
                thread_root_id: Some("$timeline-root".into()),
                thread_reply_count: 13,
                authenticity: Authenticity::VerificationViolation,
                poll: Some(Poll {
                    question: "Tea?".into(),
                    answers: vec![],
                    max_selections: 2,
                    total_voters: 0,
                    closed: false,
                    results_visible: false,
                    can_vote: true,
                    can_end: true,
                    edited: false,
                }),
                formatted_body: Some("<b>A cat</b>".into()),
                sender_avatar: Some("mxc://test/u".into()),
                emote: false,
                deleted_body: None,
                deleted_formatted_body: None,
            },
            TimelineMessage {
                id: "item-2".into(),
                event_id: None,
                transaction_id: None,
                sender_id: "@v:test".into(),
                sender_name: "V".into(),
                body: "Plain".into(),
                timestamp_ms: 8_000_000_002,
                is_own: false,
                status: MessageStatus::Sent,
                kind: MessageKind::Text,
                read_by: vec![],
                reader_count: 0,
                highlighted: false,
                notifiable: true,
                edited: false,
                reply: None,
                reactions: vec![],
                can_reply: false,
                can_edit: true,
                can_redact: false,
                can_react: true,
                pending_changes: vec![],
                edit_status: None,
                redaction_status: None,
                attachment: None,
                thread_root_id: None,
                thread_reply_count: 0,
                authenticity: Authenticity::Unknown,
                poll: None,
                formatted_body: None,
                sender_avatar: None,
                emote: true,
                deleted_body: Some("Deleted words".into()),
                deleted_formatted_body: Some("<i>Deleted</i> words".into()),
            },
        ],
        read_event_id: Some("$read-marker".into()),
        fully_read_event_id: None,
        read_start_known: true,
        membership_changes: vec![TimelineMembership {
            message_index: 1,
            id: "member-row".into(),
            user_id: "@alex:test".into(),
            name: "Alex 🦀".into(),
            timestamp_ms: 1_800_000_000_123,
            joined: true,
        }],
    }
    .write(&mut bytes);
    RoomChange {
        revision: 41,
        room: Some(RoomSummary {
            id: "!bare:test".into(),
            name: "Bare".into(),
            topic: String::new(),
            encrypted: false,
            unread_count: 1,
            notification_count: 2,
            mention_count: 0,
            unread_threads: vec![],
            unread_thread_totals: UnreadThreadTotals::default(),
            marked_unread: true,
            latest_event_id: None,
            latest_activity_ms: None,
            avatar: None,
            read_event_id: None,
            fully_read_event_id: None,
            is_space: false,
            space_children: vec![],
            notification_mode: None,
            favourite: true,
        }),
    }
    .write(&mut bytes);
    RoomChange {
        revision: 42,
        room: None,
    }
    .write(&mut bytes);
    vec![
        VerificationOffer {
            id: "offer-1".into(),
            user_id: "@o:test".into(),
            device_id: "OTHER".into(),
        },
        VerificationOffer {
            id: "offer-2".into(),
            user_id: "@p:test".into(),
            device_id: "PAD".into(),
        },
    ]
    .write(&mut bytes);
    CoreError {
        kind: CoreErrorKind::RoomUnavailable,
        message: "Room is gone".into(),
        retryable: true,
    }
    .write(&mut bytes);
    MessageLocation {
        room_id: "!linked:test".into(),
        event_id: Some("$linked".into()),
    }
    .write(&mut bytes);
    LatestEditPage {
        event_id: Some("$edit".into()),
        next: None,
    }
    .write(&mut bytes);
    LatestEditPage {
        event_id: None,
        next: Some("older".into()),
    }
    .write(&mut bytes);
    MediaStorageUsage {
        bytes: 5_000_000_003,
        known: true,
    }
    .write(&mut bytes);
    SearchIndexStatus::Retrying.write(&mut bytes);
    MemberProfile {
        name: "Member".into(),
        avatar_key: Some("mxc://test/member".into()),
    }
    .write(&mut bytes);
    // Every variant with its Rust name, so Dart can check each index maps to
    // the same-named value. The match stops the build when a variant is added
    // here in Rust without being listed.
    macro_rules! variants {
        ($t:ident: $($v:ident),*) => {{
            let _ = |value: $t| match value { $($t::$v)|* => () };
            ([$(stringify!($v)),*].len() as u32).write(&mut bytes);
            $(
                stringify!($v).to_owned().write(&mut bytes);
                $t::$v.write(&mut bytes);
            )*
        }};
    }
    variants!(MessageKind: Text, MissingKeys, Redacted, Unsupported, Poll, Sticker);
    variants!(MessageStatus: Pending, Sent, Failed);
    variants!(
        CoreErrorKind: InvalidInput,
        Authentication,
        Storage,
        Network,
        SessionExpired,
        RoomUnavailable,
        Closed
    );
    variants!(SearchIndexStatus: Ready, Indexing, Retrying);
    variants!(SyncStatus: Connecting, Online, Reconnecting, SessionExpired, Stopped);
    variants!(RoomNotificationMode: AllMessages, MentionsAndKeywords, Muted);
    variants!(
        Authenticity: Unknown,
        Verified,
        SentInClear,
        AuthenticityNotGuaranteed,
        UnknownDevice,
        UnsignedDevice,
        UnverifiedIdentity,
        VerificationViolation,
        MismatchedSender
    );
    // Present values of optional fields the samples above leave empty.
    IncomingNotification {
        room_id: "!room2:test".into(),
        event_id: "$event2".into(),
        room_name: "Room 2".into(),
        sender_id: "@e:test".into(),
        sender_name: "Eve".into(),
        body: Some("Hello".into()),
        timestamp_ms: 1_700_000_000_000,
        noisy: false,
        highlighted: true,
        authenticity: Authenticity::MismatchedSender,
        thread_root_id: None,
    }
    .write(&mut bytes);
    AccountDevicePage {
        devices: vec![AccountDevice {
            id: "LAPTOP".into(),
            name: "Laptop".into(),
            current: true,
            trust: "unverified".into(),
            last_seen_ms: None,
            last_seen_ip: Some("192.0.2.7".into()),
        }],
        total: 1,
        next_cursor: None,
    }
    .write(&mut bytes);
    ThreadPage {
        items: vec![ThreadSummary {
            root: ThreadPreview {
                event_id: "$root2".into(),
                sender_id: "@w:test".into(),
                sender_name: "W".into(),
                body: "Start".into(),
                timestamp_ms: 202,
                kind: MessageKind::Text,
                authenticity: Authenticity::Unknown,
            },
            latest: Some(ThreadPreview {
                event_id: "$latest2".into(),
                sender_id: "@z:test".into(),
                sender_name: "Z".into(),
                body: "Fern".into(),
                timestamp_ms: 303,
                kind: MessageKind::Sticker,
                authenticity: Authenticity::UnsignedDevice,
            }),
            reply_count: 4,
            read_counts: None,
        }],
        next_batch: Some("threads 2".into()),
    }
    .write(&mut bytes);
    ThreadNameState {
        name: None,
        can_rename: false,
        pending_name: Some("Renamed".into()),
        send_failed: false,
        error: None,
    }
    .write(&mut bytes);
    vec![
        MessageVersion {
            body: "Frist".into(),
            formatted_body: None,
            timestamp_ms: 9_000_000_001,
        },
        MessageVersion {
            body: "First".into(),
            formatted_body: Some("<b>First</b>".into()),
            timestamp_ms: 9_000_000_002,
        },
    ]
    .write(&mut bytes);
    CallState {
        phase: CallPhase::Reconnecting,
        microphone: false,
        camera: true,
        screen: ScreenShare::Preview,
        speaking: true,
        members: vec![
            CallMemberState {
                user_id: "@b:test".into(),
                device_id: "BDEVICE".into(),
                bloat: true,
                connected: true,
                speaking: false,
                microphone: true,
                camera: true,
                screen: false,
            },
            CallMemberState {
                user_id: "@c:test".into(),
                device_id: "CDEVICE".into(),
                bloat: false,
                connected: false,
                speaking: true,
                microphone: false,
                camera: false,
                screen: true,
            },
        ],
        notice: Some("Your camera stopped.".into()),
        ended_reason: None,
    }
    .write(&mut bytes);
    CallState {
        phase: CallPhase::Ended,
        microphone: true,
        camera: false,
        screen: ScreenShare::Off,
        speaking: false,
        members: Vec::new(),
        notice: None,
        ended_reason: Some("The call ended.".into()),
    }
    .write(&mut bytes);
    VideoSize {
        width: 1280,
        height: 720,
        rotation: 90,
    }
    .write(&mut bytes);
    io::stdout().lock().write_all(&bytes)
}
