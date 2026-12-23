//! Room-scoped recovery uses the SDK's durable requests and local echo handles.
//! A review is a snapshot, never a second queue.
use std::collections::HashMap;

use matrix_sdk::{
    ruma::events::{
        AnyMessageLikeEventContent,
        room::message::{MessageType, Relation},
    },
    send_queue::{LocalEcho, LocalEchoContent},
    store::QueuedRequestKind,
};
use sha2::{Digest, Sha256};

use super::{session::ChatSession, types::*};

const REVIEW_PAGE_SIZE: usize = 50;

fn storage(message: &str) -> CoreError {
    CoreError::new(CoreErrorKind::Storage, message, true)
}

fn read_error() -> CoreError {
    storage("Could not read the send queue. Try again.")
}

impl ChatSession {
    /// A read error must not be published as a recovery. The SDK's global
    /// local_echoes() treats a room-index error as an empty list, so enumerate
    /// the rooms explicitly and retain the last snapshot on any read error.
    pub(super) async fn room_send_issues(&self) -> Option<Vec<RoomSendIssue>> {
        let rooms = self
            .client
            .state_store()
            .load_rooms_with_unsent_requests()
            .await
            .ok()?;
        let mut issues = Vec::new();
        for id in rooms {
            let Ok(room) = self.room(id.as_str()) else {
                continue;
            };
            let queue = room.send_queue();
            let (echoes, _) = queue.subscribe().await.ok()?;
            let paused = self.client.send_queue().is_enabled() && !queue.is_enabled();
            if let Some(issue) = queue_issue(id.as_str(), &echoes, paused) {
                issues.push(issue);
            }
        }
        Some(issues)
    }

    /// Only an explicit review reads previews. Keep the room lock across
    /// the echo and durable-order reads, including for sibling timeline views.
    pub async fn failed_room_send(
        &self,
        room_id: String,
        offset: u32,
    ) -> Result<Option<RoomSendIssue>, CoreError> {
        let _guard = self.lock_room(&room_id).await?;
        let room = self.room(&room_id)?;
        let (mut echoes, _) = room
            .send_queue()
            .subscribe()
            .await
            .map_err(|_| read_error())?;
        let Some(mut issue) = queue_issue(&room_id, &echoes, false) else {
            return Ok(None);
        };
        issue.review_token = Some(review_token(&room_id, &echoes));
        if issue.waiting_count == 0 {
            return Ok(Some(issue));
        }
        // SDK local echoes append dependent media after ordinary events. Use
        // the runnable request order, including media with identical timestamps.
        let requests = self
            .client
            .state_store()
            .load_send_queue_requests(room.room_id())
            .await
            .map_err(|_| read_error())?;
        let mut order = HashMap::new();
        for (index, request) in requests.iter().enumerate() {
            let id = match &request.kind {
                QueuedRequestKind::MediaUpload { related_to, .. } => related_to,
                _ => &request.transaction_id,
            };
            order
                .entry(id.as_str())
                .or_insert((index, u64::from(request.created_at.0)));
        }
        echoes.retain(|echo| echo.transaction_id.as_str() != issue.transaction_id);
        echoes.sort_by_key(|echo| {
            let (id, dependent) = match &echo.content {
                LocalEchoContent::React { applies_to, .. } => (applies_to, true),
                _ => (&echo.transaction_id, false),
            };
            (
                order.get(id.as_str()).map_or(usize::MAX, |o| o.0),
                dependent,
            )
        });
        issue.waiting_offset = if offset < issue.waiting_count {
            offset
        } else {
            0
        };
        issue.waiting = echoes
            .iter()
            .skip(issue.waiting_offset as usize)
            .take(REVIEW_PAGE_SIZE)
            .map(|echo| {
                let mut item = describe_send(echo, true);
                if item.created_at_ms.is_none() {
                    item.created_at_ms = order.get(echo.transaction_id.as_str()).map(|o| o.1);
                }
                item
            })
            .collect();
        Ok(Some(issue))
    }

    pub async fn cancel_message(
        &self,
        room_id: String,
        transaction_id: String,
    ) -> Result<(), CoreError> {
        self.change_send(room_id, transaction_id, SendRecoveryAction::Discard, None)
            .await
            .map(|_| ())
    }

    pub async fn retry_message(
        &self,
        room_id: String,
        transaction_id: String,
    ) -> Result<(), CoreError> {
        self.change_send(room_id, transaction_id, SendRecoveryAction::Retry, None)
            .await
            .map(|_| ())
    }

    /// A stale review returns false without touching the queue. The caller
    /// must display a fresh review, never replay an action automatically.
    pub async fn recover_room_send(
        &self,
        room_id: String,
        transaction_id: String,
        action: SendRecoveryAction,
        token: String,
    ) -> Result<bool, CoreError> {
        self.change_send(room_id, transaction_id, action, Some(&token))
            .await
    }

    async fn change_send(
        &self,
        room_id: String,
        transaction_id: String,
        action: SendRecoveryAction,
        token: Option<&str>,
    ) -> Result<bool, CoreError> {
        let _guard = self.lock_room(&room_id).await?;
        let room = self.room(&room_id)?;
        let queue = room.send_queue();
        let (echoes, _) = queue.subscribe().await.map_err(|_| read_error())?;
        if let Some(token) = token {
            let Some(head) = echoes.iter().find(|echo| echo_error(echo).is_some()) else {
                return Ok(false);
            };
            let is_head = head.transaction_id.as_str() == transaction_id;
            let expects_head = action != SendRecoveryAction::CancelWaiting;
            if is_head != expects_head || token != review_token(&room_id, &echoes) {
                return Ok(false);
            }
        } else {
            // A failure can arrive between a shortcut's lookup and this call.
            require_unblocked_queue(&echoes)?;
        }
        let Some(echo) = echoes
            .into_iter()
            .find(|echo| echo.transaction_id.as_str() == transaction_id)
        else {
            if token.is_some() {
                return Ok(false);
            }
            return Err(CoreError::invalid(
                "This request has already left the send queue.",
            ));
        };
        if action == SendRecoveryAction::CancelWaiting && echo_error(&echo).is_some() {
            return Ok(false);
        }
        if action == SendRecoveryAction::Retry {
            let LocalEchoContent::Event {
                serialized_event,
                send_handle,
                ..
            } = echo.content
            else {
                return Err(CoreError::invalid(
                    "Cancel this queued change and try the action again.",
                ));
            };
            let (content, kind) = serialized_event.raw();
            if kind == super::thread_names::TYPE {
                super::thread_names::check_retry_permission(&room, content.json().get()).await?;
            }
            send_handle
                .unwedge()
                .await
                .map_err(|_| storage("Could not retry the queued message."))?;
        } else {
            let cancelled = match echo.content {
                LocalEchoContent::Event { send_handle, .. } => send_handle.abort().await,
                LocalEchoContent::React { send_handle, .. } => send_handle.abort().await,
                LocalEchoContent::Redaction { send_handle, .. } => send_handle.abort().await,
            }
            .map_err(|_| storage("Could not cancel the queued request. Try again."))?;
            if !cancelled {
                return Err(CoreError::invalid(
                    "This request has already finished sending.",
                ));
            }
        }
        if action != SendRecoveryAction::CancelWaiting {
            self.resume_room_queue(&queue).await?;
        }
        Ok(true)
    }
}

pub(super) fn require_unblocked_queue(echoes: &[LocalEcho]) -> Result<(), CoreError> {
    if echoes.iter().any(|echo| echo_error(echo).is_some()) {
        return Err(CoreError::invalid(
            "Sending is blocked. Review failed sends in this room.",
        ));
    }
    Ok(())
}

// The complete echo snapshot, including items past the last displayed page
// and edits beyond the preview, must still match when the user acts. Only
// this opaque fingerprint crosses the bridge, never raw errors or event JSON.
fn review_token(room: &str, echoes: &[LocalEcho]) -> String {
    let mut digest = Sha256::new();
    let mut field = |text: &str| {
        digest.update((text.len() as u64).to_le_bytes());
        digest.update(text.as_bytes());
    };
    field(room);
    for echo in echoes {
        field(echo.transaction_id.as_str());
        field(&echo_error(echo).map(failure_reason).unwrap_or_default());
        match &echo.content {
            LocalEchoContent::Event {
                serialized_event, ..
            } => {
                let (event, kind) = serialized_event.raw();
                field("event");
                field(kind);
                field(event.json().get());
            }
            LocalEchoContent::Redaction {
                redacts, reason, ..
            } => {
                field("redaction");
                field(redacts.as_str());
                field(reason.as_deref().unwrap_or_default());
            }
            LocalEchoContent::React {
                key, applies_to, ..
            } => {
                field("reaction");
                field(applies_to.as_str());
                field(key);
            }
        }
    }
    format!("{:x}", digest.finalize())
}

fn failure_reason(error: &matrix_sdk::QueueWedgeError) -> String {
    use matrix_sdk::QueueWedgeError::*;
    match error {
        InsecureDevices { .. } => {
            "Encryption is blocked by an untrusted device in this room.".into()
        }
        IdentityViolations { .. } => {
            "A verified identity changed. Review it before sending.".into()
        }
        CrossVerificationRequired => "Verify this device before sending encrypted messages.".into(),
        MissingMediaContent => "The local attachment is missing. Attach the file again.".into(),
        InvalidMimeType { .. } => "The attachment has an invalid file type.".into(),
        GenericApiError { msg } => api_failure_reason(msg),
    }
}

// The SDK persists generic failures as Display strings. Only accept known
// formats and emit our own copy. Never forward a server body, URL, ID or token.
fn api_failure_reason(msg: &str) -> String {
    if let Some((max, size)) = msg
        .strip_prefix("The provided media is too large to upload. Maximum upload length is ")
        .and_then(|v| v.strip_suffix(" bytes"))
        .and_then(|v| v.split_once(" bytes, tried to upload "))
        && let (Ok(max), Ok(size)) = (max.parse::<u64>(), size.parse::<u64>())
    {
        return format!("Attachment too large ({size} bytes). The server limit is {max} bytes.");
    }
    if let Some((header, _)) = msg
        .strip_prefix("the server returned an error: [")
        .and_then(|v| v.split_once(']'))
    {
        let (status, code) = header.split_once(" / ").unwrap_or((header, ""));
        if let Ok(status @ 400..=599) = status.parse::<u16>() {
            let reason = match (status, code) {
                (413, _) | (_, "M_TOO_LARGE") => "The server rejected the upload as too large",
                (_, "M_UNKNOWN_TOKEN" | "M_MISSING_TOKEN") | (401, _) => {
                    "The server requires you to sign in again"
                }
                (_, "M_NOT_FOUND") | (404, _) => "The requested resource was not found",
                (_, "M_FORBIDDEN") | (403, _) => "The server denied permission for this request",
                (_, "M_LIMIT_EXCEEDED") | (429, _) => "The server is rate limiting requests",
                (_, "M_RESOURCE_LIMIT_EXCEEDED") => "The server has reached a resource limit",
                (_, "M_UNRECOGNIZED") => "The server does not support this request",
                (_, "M_BAD_JSON" | "M_INVALID_PARAM") => "The server rejected the request format",
                (415, _) => "The server rejected this attachment type",
                _ => "The server rejected this request",
            };
            return format!("{reason} (HTTP {status}).");
        }
    }
    match msg {
        "Local-only media content was not found"
        | "Attachment storage is missing a chunk"
        | "Queued media is incomplete"
        | "Could not read queued media"
        | "Attachment chunk size is inconsistent" => "Bloat could not read the saved attachment.",
        _ if msg
            .starts_with("Fetching the `max_upload_size` value from the homeserver failed:") =>
        {
            "Could not check the server’s upload limit."
        }
        _ if msg.starts_with("deserialization failed:") => {
            "The server returned an unreadable response."
        }
        _ => "The SDK did not provide a recognizable failure reason.",
    }
    .into()
}

fn echo_error(echo: &LocalEcho) -> Option<&matrix_sdk::QueueWedgeError> {
    match &echo.content {
        LocalEchoContent::Event { send_error, .. }
        | LocalEchoContent::Redaction { send_error, .. } => send_error.as_ref(),
        LocalEchoContent::React { .. } => None,
    }
}

fn describe_send(echo: &LocalEcho, preview: bool) -> QueuedSend {
    let mut row = QueuedSend {
        transaction_id: echo.transaction_id.to_string(),
        kind: String::new(),
        created_at_ms: None,
        preview: String::new(),
    };
    row.kind = match &echo.content {
        LocalEchoContent::Redaction { .. } => "removal",
        LocalEchoContent::React { .. } => "reaction",
        LocalEchoContent::Event {
            serialized_event,
            send_handle,
            ..
        } => {
            row.created_at_ms = Some(send_handle.created_at.0.into());
            if serialized_event.raw().1 == super::thread_names::TYPE {
                "thread name"
            } else {
                match serialized_event.deserialize() {
                    Ok(AnyMessageLikeEventContent::RoomMessage(content)) => {
                        if preview {
                            row.preview = content
                                .msgtype
                                .body()
                                .chars()
                                .take(100)
                                .map(|c| if c.is_control() { ' ' } else { c })
                                .collect();
                        }
                        if matches!(content.relates_to, Some(Relation::Replacement(_))) {
                            "edit"
                        } else if matches!(
                            content.msgtype,
                            MessageType::Image(_)
                                | MessageType::Audio(_)
                                | MessageType::Video(_)
                                | MessageType::File(_)
                        ) {
                            "attachment"
                        } else {
                            "message"
                        }
                    }
                    Ok(AnyMessageLikeEventContent::Reaction(_)) => "reaction",
                    Ok(AnyMessageLikeEventContent::UnstablePollResponse(_)) => "vote",
                    Ok(AnyMessageLikeEventContent::UnstablePollEnd(_)) => "poll closure",
                    _ => "message",
                }
            }
        }
    }
    .to_owned();
    row
}

fn queue_issue(room_id: &str, echoes: &[LocalEcho], paused: bool) -> Option<RoomSendIssue> {
    // The SDK appends dependent media echoes after regular messages. Find
    // the failed echo by its error, never by its position in this array.
    let failure = echoes
        .iter()
        .find_map(|echo| echo_error(echo).map(|e| (echo, e)));
    let (head, reason, retrying) = if let Some((head, error)) = failure {
        (head, failure_reason(error), false)
    } else if paused {
        (
            echoes.first()?,
            "Waiting to retry automatically.".into(),
            true,
        )
    } else {
        return None;
    };
    let row = describe_send(head, false);
    Some(RoomSendIssue {
        room_id: room_id.to_owned(),
        transaction_id: row.transaction_id,
        kind: row.kind,
        created_at_ms: row.created_at_ms,
        reason,
        can_retry: !retrying && matches!(head.content, LocalEchoContent::Event { .. }),
        retrying,
        waiting_count: u32::try_from(echoes.len() - 1).unwrap_or(u32::MAX),
        review_token: None,
        waiting_offset: 0,
        waiting: Vec::new(),
    })
}

#[cfg(test)]
mod queue_reason_tests {
    use super::*;
    use matrix_sdk::QueueWedgeError;

    #[test]
    fn saved_reasons_never_forward_server_or_device_details() {
        for (input, expected) in [
            (
                "the server returned an error: [413 / M_TOO_LARGE] SECRET",
                "too large (HTTP 413)",
            ),
            (
                "the server returned an error: [403 / M_FORBIDDEN] SECRET",
                "denied permission",
            ),
            (
                "the server returned an error: [400 / SECRET] SECRET",
                "HTTP 400",
            ),
            (
                "the server returned an error: [SECRET] SECRET",
                "recognizable",
            ),
            ("SECRET https://server/private", "recognizable"),
        ] {
            let result = failure_reason(&QueueWedgeError::GenericApiError { msg: input.into() });
            assert!(result.contains(expected));
            assert!(!result.contains("SECRET"));
        }
        let too_big = matrix_sdk::media::MediaError::MediaTooLargeToUpload {
            max: 42u32.into(),
            current: 100u32.into(),
        };
        let error = matrix_sdk::Error::from(too_big);
        assert_eq!(
            failure_reason(&QueueWedgeError::from(&error)),
            "Attachment too large (100 bytes). The server limit is 42 bytes."
        );
        assert!(failure_reason(&QueueWedgeError::CrossVerificationRequired).contains("Verify"));
        assert!(failure_reason(&QueueWedgeError::MissingMediaContent).contains("missing"));
    }
}
