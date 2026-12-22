//! Deterministic fixtures for the production transport. No network or account data.
use super::types::*;
use crate::ffi::StreamSink;

pub(crate) fn validate(rows: u32, body_bytes: u32, batches: u32) -> Result<(), CoreError> {
    if rows > 1000 || body_bytes > 8192 || batches > 256 {
        return Err(CoreError::new(
            CoreErrorKind::InvalidInput,
            "Benchmark dimensions exceed their limits.",
            false,
        ));
    }
    Ok(())
}

pub fn benchmark_scalar(value: u32) -> u32 {
    value.wrapping_add(1)
}

pub(crate) fn timeline(rows: u32, body_bytes: u32, sequence: u32) -> TimelineUpdate {
    TimelineUpdate {
        subscription_id: 7,
        sequence,
        read_event_id: None,
        fully_read_event_id: None,
        read_start_known: false,
        membership_changes: Vec::new(),
        messages: (0..rows)
            .map(|i| TimelineMessage {
                poll: None,
                authenticity: Authenticity::Verified,
                thread_root_id: None,
                thread_reply_count: 0,
                id: format!("fixture-{sequence}-{i}"),
                event_id: Some(format!("$fixture-{sequence}-{i}")),
                transaction_id: None,
                sender_id: format!("@user{}:fixture.invalid", i % 16),
                sender_name: format!("User {} 🦀", i % 16),
                body: format!("{sequence}:{i}:{}", "x".repeat(body_bytes as usize)),
                formatted_body: None,
                sender_avatar: None,
                timestamp_ms: 1_700_000_000_000 + i64::from(sequence) * 1000 + i64::from(i),
                is_own: i % 8 == 0,
                status: MessageStatus::Sent,
                kind: MessageKind::Text,
                read_by: Vec::new(),
                reader_count: 0,
                highlighted: false,
                notifiable: true,
                edited: false,
                reply: None,
                reactions: Vec::new(),
                can_reply: true,
                can_edit: i % 8 == 0,
                can_redact: i % 8 == 0,
                can_react: true,
                pending_changes: Vec::new(),
                edit_status: None,
                redaction_status: None,
                attachment: None,
                emote: false,
                deleted_body: None,
                deleted_formatted_body: None,
            })
            .collect(),
    }
}

pub(crate) fn rooms(rows: u32) -> Vec<RoomSummary> {
    (0..rows)
        .map(|i| RoomSummary {
            favourite: false,
            notification_mode: None,
            is_space: false,
            space_children: Vec::new(),
            id: format!("!room{i}:fixture.invalid"),
            name: format!("Room {i} 🦀"),
            topic: format!("Fixture topic {i}"),
            encrypted: i % 2 == 0,
            unread_count: i % 11,
            notification_count: i % 11,
            mention_count: 0,
            unread_threads: Vec::new(),
            unread_thread_totals: UnreadThreadTotals::default(),
            marked_unread: false,
            latest_event_id: None,
            latest_activity_ms: Some(u64::from(i)),
            avatar: None,
            read_event_id: None,
            fully_read_event_id: None,
        })
        .collect()
}

fn number(output: &mut Vec<u8>, value: u32) {
    output.extend(value.to_le_bytes());
}
fn string(output: &mut Vec<u8>, value: &str) {
    number(output, value.len() as u32);
    output.extend(value.as_bytes());
}
fn optional(output: &mut Vec<u8>, value: Option<&str>) {
    if let Some(value) = value {
        string(output, value);
    } else {
        number(output, u32::MAX);
    }
}

pub(crate) fn encode_timeline(value: TimelineUpdate) -> Vec<u8> {
    let mut output = Vec::new();
    number(&mut output, value.subscription_id);
    number(&mut output, value.sequence);
    number(&mut output, value.messages.len() as u32);
    for row in value.messages {
        string(&mut output, &row.id);
        optional(&mut output, row.event_id.as_deref());
        optional(&mut output, row.transaction_id.as_deref());
        string(&mut output, &row.sender_id);
        string(&mut output, &row.sender_name);
        string(&mut output, &row.body);
        output.extend(row.timestamp_ms.to_le_bytes());
        number(&mut output, u32::from(row.is_own));
        number(
            &mut output,
            match row.status {
                MessageStatus::Pending => 0,
                MessageStatus::Sent => 1,
                MessageStatus::Failed => 2,
            },
        );
        number(
            &mut output,
            match row.kind {
                MessageKind::Text => 0,
                MessageKind::MissingKeys => 1,
                MessageKind::Redacted => 2,
                MessageKind::Unsupported => 3,
                MessageKind::Poll => 4,
                MessageKind::Sticker => 5,
            },
        );
    }
    output
}
pub async fn benchmark_bytes(
    rows: u32,
    body_bytes: u32,
    sequence: u32,
) -> Result<Vec<u8>, CoreError> {
    validate(rows, body_bytes, 1)?;
    Ok(encode_timeline(timeline(rows, body_bytes, sequence)))
}
pub async fn benchmark_timeline(
    rows: u32,
    body_bytes: u32,
    sequence: u32,
) -> Result<TimelineUpdate, CoreError> {
    validate(rows, body_bytes, 1)?;
    Ok(timeline(rows, body_bytes, sequence))
}
pub async fn benchmark_rooms(rows: u32) -> Result<Vec<RoomSummary>, CoreError> {
    validate(rows, 0, 1)?;
    Ok(rooms(rows))
}
pub async fn benchmark_stream(
    rows: u32,
    body_bytes: u32,
    batches: u32,
    sink: StreamSink<TimelineUpdate>,
) -> Result<(), CoreError> {
    validate(rows, body_bytes, batches)?;
    for sequence in 0..batches {
        if sink
            .add(timeline(rows, body_bytes, sequence))
            .await
            .is_err()
        {
            break;
        }
        tokio::task::yield_now().await;
    }
    Ok(())
}
