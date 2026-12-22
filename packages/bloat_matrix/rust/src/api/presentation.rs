//! SDK-derived presentation facts. Never infer identity from a display name.
use matrix_sdk::ruma::events::room::message::MessageType;
use std::collections::HashMap;

use super::types::{
    Authenticity, CoreError, MessageKind, MessageReaction, MessageReader, MessageStatus,
    ReactionDetailsPage, ReactionParticipant, ReplyPreview, TimelineMembership, TimelineMessage,
};
use matrix_sdk::{
    Room,
    deserialized_responses::{ShieldState, TimelineEvent},
    ruma::{OwnedUserId, UserId, events::receipt::Receipt},
};
use matrix_sdk_ui::timeline::{
    EventSendState, EventTimelineItem, MembershipChange, MsgLikeKind, TimelineDetails,
    TimelineEventShieldState, TimelineEventShieldStateCode, TimelineItem, TimelineItemContent,
};

const MAX_VISIBLE_MESSAGES: usize = 500;
/// Readers listed on one message. Any server in the room can send receipts
/// for as many made-up users as it likes; `reader_count` still counts them all.
const MAX_READERS: usize = 64;

/// Up to [`MAX_READERS`] readers other than `own`, keeping the `sender`'s own
/// receipt, and how many readers there are in all.
fn bounded_readers<'a>(
    receipts: impl IntoIterator<Item = (&'a OwnedUserId, &'a Receipt)>,
    own: Option<&UserId>,
    sender: &UserId,
) -> (Vec<MessageReader>, u32) {
    let reader = |user: &OwnedUserId, receipt: &Receipt| MessageReader {
        user_id: user.to_string(),
        timestamp_ms: receipt.ts.map(|time| u64::from(time.get())),
    };
    let (mut readers, mut count, mut author) = (Vec::new(), 0u32, None);
    for (user, receipt) in receipts {
        if own.is_some_and(|own| own.as_str() == user.as_str()) {
            continue;
        }
        count = count.saturating_add(1);
        if readers.len() < MAX_READERS {
            readers.push(reader(user, receipt));
        } else if user.as_str() == sender.as_str() {
            author = Some(reader(user, receipt));
        }
    }
    if let (Some(author), Some(last)) = (author, readers.last_mut()) {
        *last = author;
    }
    (readers, count)
}

impl super::session::ChatSession {
    pub async fn reaction_details(
        &self,
        room_id: String,
        row_id: String,
        from: Option<String>,
    ) -> Result<ReactionDetailsPage, CoreError> {
        let (_, event) = self.message_target(&room_id, &row_id).await?;
        let participants = event
            .content()
            .reactions()
            .into_iter()
            .flat_map(|reactions| {
                reactions.iter().flat_map(|(key, senders)| {
                    senders.keys().map(|sender| ReactionParticipant {
                        key: key.clone(),
                        sender_id: sender.to_string(),
                    })
                })
            })
            .collect();
        reaction_page(participants, from)
    }
}

fn reaction_page(
    mut participants: Vec<ReactionParticipant>,
    from: Option<String>,
) -> Result<ReactionDetailsPage, CoreError> {
    participants.sort_by(|a, b| (&a.key, &a.sender_id).cmp(&(&b.key, &b.sender_id)));
    let total = participants.len().min(u32::MAX as usize) as u32;
    if let Some(from) = from {
        let after: (String, String) = serde_json::from_str(&from)
            .map_err(|_| CoreError::invalid("Invalid reaction page. Reopen reaction details."))?;
        participants.retain(|entry| (&entry.key, &entry.sender_id) > (&after.0, &after.1));
    }
    let has_more = participants.len() > 200;
    participants.truncate(200);
    let next_cursor = if has_more {
        participants.last().map(|entry| {
            serde_json::to_string(&(&entry.key, &entry.sender_id)).expect("string cursor")
        })
    } else {
        None
    };
    Ok(ReactionDetailsPage {
        participants,
        total,
        next_cursor,
    })
}

fn code(code: TimelineEventShieldStateCode) -> Authenticity {
    use TimelineEventShieldStateCode as C;
    match code {
        C::SentInClear => Authenticity::SentInClear,
        C::AuthenticityNotGuaranteed => Authenticity::AuthenticityNotGuaranteed,
        C::UnknownDevice => Authenticity::UnknownDevice,
        C::UnsignedDevice => Authenticity::UnsignedDevice,
        C::UnverifiedIdentity => Authenticity::UnverifiedIdentity,
        C::VerificationViolation => Authenticity::VerificationViolation,
        C::MismatchedSender => Authenticity::MismatchedSender,
    }
}
fn verification(info: &matrix_sdk::deserialized_responses::EncryptionInfo) -> Authenticity {
    // Lax preserves the SDK's specific identity-change reason. Strict supplies
    // the unverified-identity warning that lax deliberately omits.
    let shield = match info.verification_state.to_shield_state_lax() {
        ShieldState::None => info.verification_state.to_shield_state_strict(),
        other => other,
    };
    match shield {
        ShieldState::None => Authenticity::Verified,
        ShieldState::Red { code: reason, .. } | ShieldState::Grey { code: reason, .. } => {
            let reason: TimelineEventShieldStateCode = reason.into();
            code(reason)
        }
    }
}
pub(super) fn timeline_authenticity(event: &EventTimelineItem) -> Authenticity {
    match event.get_shield(false) {
        TimelineEventShieldState::Red { code: reason }
        | TimelineEventShieldState::Grey { code: reason } => code(reason),
        TimelineEventShieldState::None => event
            .encryption_info()
            .map(verification)
            .unwrap_or(Authenticity::Unknown),
    }
}
pub(super) fn event_authenticity(event: &TimelineEvent, room: &Room) -> Authenticity {
    cached_authenticity(event, room.encryption_state().is_encrypted())
}
pub(super) fn cached_authenticity(event: &TimelineEvent, encrypted: bool) -> Authenticity {
    if let Some(info) = event.encryption_info() {
        return verification(info);
    }
    // An encrypted event awaiting keys has no verified plaintext to decorate.
    // Any other event without encryption info, such as a sticker or a poll,
    // was sent in the clear, as the SDK timeline's shield also reports.
    let kind = event.raw().get_field::<String>("type").ok().flatten();
    if encrypted && kind.is_some_and(|kind| kind != "m.room.encrypted") {
        Authenticity::SentInClear
    } else {
        Authenticity::Unknown
    }
}
pub(super) fn format_sender_name(
    user: &matrix_sdk::ruma::UserId,
    name: Option<impl std::fmt::Display + Into<String>>,
    ambiguous: bool,
) -> String {
    match name {
        Some(name) if ambiguous => format!("{name} ({user})"),
        Some(name) => name.into(),
        None => user.to_string(),
    }
}
pub(super) async fn sender_name(room: &Room, user: &matrix_sdk::ruma::UserId) -> String {
    match room.get_member_no_sync(user).await.ok().flatten() {
        Some(member) => format_sender_name(user, member.display_name(), member.name_ambiguous()),
        None => user.to_string(),
    }
}

/// Whether `content` is an action (`m.emote`), as written with /me.
pub(super) fn is_emote(content: &TimelineItemContent) -> bool {
    content
        .as_message()
        .is_some_and(|message| matches!(message.msgtype(), MessageType::Emote(_)))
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
            MsgLikeKind::Poll(poll) => (poll.results().question, MessageKind::Poll),
            MsgLikeKind::Sticker(sticker) => {
                let body = sticker.content().body.trim();
                (
                    if body.is_empty() { "Sticker" } else { body }.to_owned(),
                    MessageKind::Sticker,
                )
            }
            _ => (
                "This message type is not supported yet".to_owned(),
                MessageKind::Unsupported,
            ),
        }),
        _ => None,
    }
}

/// Content the removal action accepts, from its sender or from a moderator
/// with redact power: every `m.room.message` type (text, notices, emotes,
/// images, files, audio, video and locations), polls and stickers. Placeholders
/// for undecryptable, unsupported or already removed events are not offered.
pub(super) fn removable_content(content: &TimelineItemContent) -> bool {
    content.as_message().is_some() || content.is_poll() || content.is_sticker()
}

/// [`removable_content`] for a projected row. [`message_body`] gives every
/// `m.room.message` type the `Text` kind.
pub(super) fn removable_kind(kind: &MessageKind) -> bool {
    matches!(
        kind,
        MessageKind::Text | MessageKind::Poll | MessageKind::Sticker
    )
}

pub(super) fn has_spoiler_markup(html: &str) -> bool {
    let marker = b"data-mx-spoiler";
    html.as_bytes()
        .windows(marker.len())
        .any(|word| word.eq_ignore_ascii_case(marker))
}

pub(super) fn spoiler_content(content: &serde_json::Value) -> bool {
    content["format"] == "org.matrix.custom.html"
        && content["formatted_body"]
            .as_str()
            .is_some_and(has_spoiler_markup)
}

fn formatted_message(content: &TimelineItemContent) -> Option<&str> {
    let message = content.as_message()?;
    let formatted = match message.msgtype() {
        MessageType::Text(value) => value.formatted.as_ref(),
        MessageType::Notice(value) => value.formatted.as_ref(),
        MessageType::Image(value) => value.formatted.as_ref(),
        MessageType::File(value) => value.formatted.as_ref(),
        MessageType::Video(value) => value.formatted.as_ref(),
        MessageType::Audio(value) => value.formatted.as_ref(),
        MessageType::Emote(value) => value.formatted.as_ref(),
        _ => None,
    }?;
    (formatted.format == matrix_sdk::ruma::events::room::message::MessageFormat::Html)
        .then_some(formatted.body.as_str())
}

pub(super) fn preview_body(content: &TimelineItemContent) -> Option<(String, MessageKind)> {
    let (body, kind) = message_body(content)?;
    Some((
        if formatted_message(content).is_some_and(has_spoiler_markup) {
            "Spoiler".to_owned()
        } else {
            body
        },
        kind,
    ))
}

fn send_status(value: &EventSendState) -> MessageStatus {
    match value {
        EventSendState::NotSentYet { .. } => MessageStatus::Pending,
        EventSendState::SendingFailed { .. } => MessageStatus::Failed,
        EventSendState::Sent { .. } => MessageStatus::Sent,
    }
}

fn profile_name(event: &EventTimelineItem) -> String {
    match event.sender_profile() {
        TimelineDetails::Ready(profile) => format_sender_name(
            event.sender(),
            profile.display_name.as_deref(),
            profile.display_name_ambiguous,
        ),
        _ => event.sender().to_string(),
    }
}

/// Keep notices separate so even a burst of joins cannot displace chat,
/// move its read frontier or change the targets for message actions.
pub(super) fn membership_changes<'a>(
    items: impl DoubleEndedIterator<Item = &'a TimelineItem>,
    messages: &[TimelineMessage],
) -> Vec<TimelineMembership> {
    let mut changes = Vec::new();
    let mut before = messages.len();
    for item in items.rev() {
        if before > 0 && messages[before - 1].id == item.unique_id().0 {
            before -= 1;
            if before == 0 && messages.len() == MAX_VISIBLE_MESSAGES {
                break;
            }
            continue;
        }
        let Some(event) = item.as_event() else {
            continue;
        };
        let TimelineItemContent::MembershipChange(member) = event.content() else {
            continue;
        };
        let joined = match member.change() {
            Some(MembershipChange::Joined | MembershipChange::InvitationAccepted) => true,
            Some(MembershipChange::Left) => false,
            _ => continue,
        };
        if event.sender() != member.user_id() {
            continue;
        }
        changes.push(TimelineMembership {
            message_index: before as u32,
            id: item.unique_id().0.clone(),
            user_id: member.user_id().to_string(),
            name: profile_name(event),
            timestamp_ms: u64::from(event.timestamp().get()).min(i64::MAX as u64) as i64,
            joined,
        });
        if changes.len() == MAX_VISIBLE_MESSAGES {
            break;
        }
    }
    changes.reverse();
    changes
}

pub(super) fn map_window_for_user<'a>(
    items: impl DoubleEndedIterator<Item = &'a TimelineItem>,
    user: Option<&matrix_sdk::ruma::UserId>,
) -> Vec<TimelineMessage> {
    let mut events = items
        .rev()
        .filter_map(|item| {
            let event = item.as_event()?;
            if super::thread_names::is_name_item(event) {
                return None;
            }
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
    events
        .iter()
        .map(|(item, event)| {
            let (body, kind) = message_body(event.content()).expect("filtered message content");
            let reply = event.content().in_reply_to().map(|reply| {
                // A live loaded target overrides embedded details, including edits
                // and redactions. Never keep showing a removed message's old quote.
                let (sender_id, sender_name, body, unavailable, image, emote) =
                    if let Some(target) = by_id.get(reply.event_id.as_str()) {
                        (
                            target.sender().to_string(),
                            profile_name(target),
                            preview_body(target.content())
                                .map(|value| value.0)
                                .unwrap_or_else(|| "Earlier event".to_owned()),
                            false,
                            super::media::reply_image(target.content()),
                            is_emote(target.content()),
                        )
                    } else if let TimelineDetails::Ready(target) = reply.event {
                        let name = match target.sender_profile {
                            TimelineDetails::Ready(profile) => format_sender_name(
                                &target.sender,
                                profile.display_name,
                                profile.display_name_ambiguous,
                            ),
                            _ => target.sender.to_string(),
                        };
                        (
                            target.sender.to_string(),
                            name,
                            preview_body(&target.content)
                                .map(|value| value.0)
                                .unwrap_or_else(|| "Earlier event".to_owned()),
                            false,
                            super::media::reply_image(&target.content),
                            is_emote(&target.content),
                        )
                    } else {
                        (
                            String::new(),
                            String::new(),
                            "Earlier message — click to load".to_owned(),
                            true,
                            None,
                            false,
                        )
                    };
                let authenticity = by_id
                    .get(reply.event_id.as_str())
                    .map(|target| timeline_authenticity(target))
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
                    image,
                    emote,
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
            let editable = event
                .content()
                .as_message()
                .is_some_and(|message| super::message_actions::editable_body(message.msgtype()));
            let (read_by, reader_count) =
                bounded_readers(event.read_receipts(), user, event.sender());
            TimelineMessage {
                poll: super::polls::presentation(event, user),
                authenticity: timeline_authenticity(event),
                id: item.unique_id().0.clone(),
                event_id: event.event_id().map(ToString::to_string),
                transaction_id: event.transaction_id().map(ToString::to_string),
                sender_id: event.sender().to_string(),
                sender_name: profile_name(event),
                sender_avatar: match event.sender_profile() {
                    TimelineDetails::Ready(profile) => {
                        profile.avatar_url.as_ref().map(ToString::to_string)
                    }
                    _ => None,
                },
                body,
                formatted_body: formatted_message(event.content()).and_then(|html| {
                    if html.len() <= 64_000 {
                        Some(html.to_owned())
                    } else if has_spoiler_markup(html) {
                        Some("<span data-mx-spoiler>Spoiler</span>".to_owned())
                    } else {
                        None
                    }
                }),
                timestamp_ms: u64::from(event.timestamp().get()).min(i64::MAX as u64) as i64,
                is_own: event.is_own(),
                status: event
                    .send_state()
                    .map(send_status)
                    .unwrap_or(MessageStatus::Sent),
                kind,
                read_by,
                reader_count,
                highlighted: event.is_highlighted(),
                notifiable: false,
                edited: event
                    .content()
                    .as_message()
                    .is_some_and(|message| message.is_edited()),
                reply,
                reactions,
                can_reply: (event.content().as_message().is_some() || event.content().is_sticker())
                    && event.can_be_replied_to(),
                can_edit: editable && event.is_editable(),
                can_redact: removable_content(event.content())
                    && event.is_own()
                    && event.is_remote_event(),
                can_react: (event.content().as_message().is_some() || event.content().is_sticker())
                    && event.event_id().is_some(),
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
                emote: is_emote(event.content()),
                deleted_body: None,
                deleted_formatted_body: None,
            }
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn readers_are_bounded_and_counted_and_keep_the_authors_receipt() {
        use matrix_sdk::ruma::{MilliSecondsSinceUnixEpoch, UInt, user_id};
        let own = user_id!("@own:test");
        let author = user_id!("@author:test");
        let receipt = Receipt::new(MilliSecondsSinceUnixEpoch(UInt::from(7u32)));
        // Just over the Dart reader's 100,000-item list limit, with the
        // author's receipt last.
        let mut users: Vec<OwnedUserId> = (0..100_001)
            .map(|index| UserId::parse(format!("@reader-{index}:test")).unwrap())
            .collect();
        users.insert(1, own.to_owned());
        users.push(author.to_owned());
        let (readers, count) =
            bounded_readers(users.iter().map(|user| (user, &receipt)), Some(own), author);
        assert_eq!(count, 100_002);
        assert_eq!(readers.len(), MAX_READERS);
        assert_eq!(readers[0].user_id, "@reader-0:test");
        assert_eq!(readers[1].user_id, "@reader-1:test");
        assert_eq!(readers[MAX_READERS - 1].user_id, author.as_str());
        assert_eq!(readers[MAX_READERS - 1].timestamp_ms, Some(7));
        assert!(readers.iter().all(|reader| reader.user_id != own.as_str()));
        // One over the cap; within it the list is unchanged.
        let (readers, count) = bounded_readers(
            users[..MAX_READERS + 2].iter().map(|user| (user, &receipt)),
            Some(own),
            author,
        );
        assert_eq!(
            (readers.len(), count),
            (MAX_READERS, MAX_READERS as u32 + 1)
        );
        let (readers, count) = bounded_readers(
            users[..5].iter().map(|user| (user, &receipt)),
            Some(own),
            author,
        );
        assert_eq!((readers.len(), count), (4, 4));
    }
    #[test]
    fn reaction_details_include_keys_and_senders_beyond_inline_previews() {
        let all = (0..101)
            .flat_map(|key| {
                (0..25).map(move |sender| ReactionParticipant {
                    key: format!("reaction-{key:03}"),
                    sender_id: format!("@sender-{sender:03}:test"),
                })
            })
            .collect::<Vec<_>>();
        let mut cursor = None;
        let mut actual = Vec::new();
        loop {
            let page = reaction_page(all.clone(), cursor).unwrap();
            assert_eq!(page.total, 2525);
            assert!(page.participants.len() <= 200);
            actual.extend(
                page.participants
                    .into_iter()
                    .map(|entry| (entry.key, entry.sender_id)),
            );
            cursor = page.next_cursor;
            if cursor.is_none() {
                break;
            }
        }
        assert_eq!(
            actual,
            all.into_iter()
                .map(|entry| (entry.key, entry.sender_id))
                .collect::<Vec<_>>()
        );
    }
    #[test]
    fn sdk_verification_warnings_cannot_be_projected_as_verified() {
        use matrix_sdk::deserialized_responses::{
            AlgorithmInfo, DeviceLinkProblem, EncryptionInfo, VerificationLevel, VerificationState,
        };
        let mut info = EncryptionInfo {
            sender: matrix_sdk::ruma::UserId::parse("@peer:test").unwrap(),
            sender_device: None,
            forwarder: None,
            algorithm_info: AlgorithmInfo::MegolmV1AesSha2 {
                curve25519_key: "fixture".into(),
                sender_claimed_keys: Default::default(),
                session_id: None,
            },
            verification_state: VerificationState::Verified,
        };
        assert_eq!(verification(&info), Authenticity::Verified);
        for (level, expected) in [
            (
                VerificationLevel::VerificationViolation,
                Authenticity::VerificationViolation,
            ),
            (
                VerificationLevel::MismatchedSender,
                Authenticity::MismatchedSender,
            ),
            (
                VerificationLevel::UnverifiedIdentity,
                Authenticity::UnverifiedIdentity,
            ),
            (
                VerificationLevel::UnsignedDevice,
                Authenticity::UnsignedDevice,
            ),
            (
                VerificationLevel::None(DeviceLinkProblem::MissingDevice),
                Authenticity::UnknownDevice,
            ),
            (
                VerificationLevel::None(DeviceLinkProblem::InsecureSource),
                Authenticity::AuthenticityNotGuaranteed,
            ),
        ] {
            info.verification_state = VerificationState::Unverified(level);
            assert_eq!(verification(&info), expected);
        }
    }
}
