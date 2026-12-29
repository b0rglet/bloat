//! SDK-owned durable uploads and encrypted cache. Payloads never enter snapshots.
use std::{collections::HashSet, io::Read, sync::Arc, time::Duration};

use futures_util::{StreamExt, future::BoxFuture, stream};
use matrix_sdk::{
    Client, Error, Room,
    attachment::{AttachmentConfig, AttachmentInfo, BaseAudioInfo, BaseFileInfo, BaseVideoInfo},
    check_validity_of_replacement_events,
    deserialized_responses::TimelineEvent,
    media::{MediaFetcher, MediaFormat, MediaRequestParameters},
    room::{IncludeRelations, RelationsOptions},
    ruma::{
        EventId,
        events::{
            AnySyncMessageLikeEvent, AnySyncTimelineEvent, SyncMessageLikeEvent,
            relation::RelationType,
            room::{
                MediaSource,
                message::{
                    MessageType, OriginalSyncRoomMessageEvent, Relation, SyncRoomMessageEvent,
                },
            },
        },
    },
};
use matrix_sdk_ui::timeline::{EventSendState, TimelineItemContent};
use sha2::{Digest, Sha256};
use tokio::sync::{Mutex, Semaphore};
use zeroize::Zeroizing;

use super::{client_setup::transport_client_builder, session::ChatSession, types::*};

#[path = "media_edit_filter.rs"]
mod edit_filter;

pub const MAX_MEDIA_BYTES: usize = 16 * 1024 * 1024;
/// The longest one download may hold a download slot, including waits that
/// its HTTP timeout does not cover, such as a token refresh. With both slots
/// held, every uncached preview would otherwise wait until restart.
pub(super) const MEDIA_SLOT_DEADLINE: Duration = if cfg!(test) {
    Duration::from_secs(6)
} else {
    Duration::from_secs(150)
};

fn media_error() -> Error {
    std::io::Error::other("Media is unavailable or exceeds the 16 MiB download limit.").into()
}

/// A media request that the homeserver answered with an error status, or
/// whose response exceeded its size limit. Other media errors are transport
/// failures.
#[derive(Debug)]
enum MediaRefusal {
    Status(u16),
    TooLarge,
}
impl std::fmt::Display for MediaRefusal {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str("Media is unavailable or exceeds the 16 MiB download limit.")
    }
}
impl std::error::Error for MediaRefusal {}

fn refusal(reason: MediaRefusal) -> Error {
    std::io::Error::other(reason).into()
}

/// Whether a media request failed for good rather than transiently: the
/// homeserver answered with a client error other than a timeout or rate limit,
/// or the response exceeded its size limit. Transport failures and server
/// errors may succeed on a later attempt.
pub(super) fn lasting_media_failure(error: &Error) -> bool {
    let status = match error {
        Error::Io(error) => match error
            .get_ref()
            .and_then(|inner| inner.downcast_ref::<MediaRefusal>())
        {
            Some(MediaRefusal::TooLarge) => return true,
            Some(MediaRefusal::Status(status)) => *status,
            None => return false,
        },
        error => match error.as_client_api_error() {
            Some(error) => error.status_code.as_u16(),
            None => return false,
        },
    };
    (400..500).contains(&status) && status != 408 && status != 429
}

/// Uses SDK-negotiated Matrix media endpoints on the account's homeserver only. Redirects
/// are disabled so bearer tokens cannot escape to a redirected origin.
#[derive(Debug)]
pub(super) struct BoundedMediaFetcher {
    http: reqwest::Client,
    slots: Semaphore,
    refresh: Mutex<()>,
}
impl BoundedMediaFetcher {
    pub(super) fn streaming(
        homeserver: &url::Url,
        certificates: Option<Vec<reqwest::Certificate>>,
    ) -> Result<Arc<Self>, CoreError> {
        let http = transport_client_builder(homeserver, certificates)
            .redirect(reqwest::redirect::Policy::none())
            .connect_timeout(Duration::from_secs(15))
            .read_timeout(Duration::from_secs(30))
            .build()
            .map_err(|_| CoreError::invalid("Could not initialize attachment downloads."))?;
        Ok(Arc::new(Self {
            http,
            slots: Semaphore::new(2),
            refresh: Mutex::new(()),
        }))
    }
    pub fn new(
        homeserver: &url::Url,
        certificates: Option<Vec<reqwest::Certificate>>,
    ) -> Result<Arc<Self>, CoreError> {
        let http = transport_client_builder(homeserver, certificates)
            .redirect(reqwest::redirect::Policy::none())
            .connect_timeout(Duration::from_secs(15))
            .timeout(Duration::from_secs(120))
            .build()
            .map_err(|_| CoreError::invalid("Could not initialize attachment downloads."))?;
        Ok(Arc::new(Self {
            http,
            slots: Semaphore::new(2),
            refresh: Mutex::new(()),
        }))
    }

    pub(super) async fn response(
        &self,
        client: &Client,
        url: url::Url,
        authenticated: bool,
    ) -> Result<reqwest::Response, Error> {
        for attempt in 0..=1 {
            let token = if authenticated {
                Some(Zeroizing::new(
                    client.access_token().ok_or(Error::AuthenticationRequired)?,
                ))
            } else {
                None
            };
            let mut request = self.http.get(url.clone());
            if let Some(token) = &token {
                request = request.bearer_auth(token.as_str());
            }
            let response = request.send().await.map_err(|_| media_error())?;
            if authenticated && response.status() == reqwest::StatusCode::UNAUTHORIZED {
                use matrix_sdk::ruma::api::{
                    client::uiaa::UiaaResponse,
                    error::{ErrorBody, ErrorKind, FromHttpResponseError, StandardErrorBody},
                };
                // Error responses are untrusted too; never buffer an unbounded
                // body merely to decide whether SDK token recovery applies.
                let bytes = bounded_bytes(response, 8 * 1024).await?;
                let body: StandardErrorBody =
                    serde_json::from_slice(&bytes).map_err(|_| media_error())?;
                let unknown_token = matches!(body.kind, ErrorKind::UnknownToken { .. });
                let error = matrix_sdk::HttpError::Api(Box::new(FromHttpResponseError::Server(
                    UiaaResponse::MatrixError(matrix_sdk::ruma::api::error::Error::new(
                        reqwest::StatusCode::UNAUTHORIZED,
                        ErrorBody::Standard(body),
                    )),
                )));
                if attempt != 0 || !unknown_token {
                    return Err(error.into());
                }
                // Serialize recovery for this account's two download slots.
                // A sibling download or SDK sync may already have rotated the
                // rejected token. The SDK owns rotation, its refresh lock and
                // session-change persistence; we only retry the bounded GET.
                let _refresh = self.refresh.lock().await;
                if client.access_token().as_deref() == token.as_ref().map(|v| v.as_str())
                    && let Err(refresh_error) = client.refresh_access_token().await
                {
                    if matches!(
                        refresh_error,
                        matrix_sdk::RefreshTokenError::RefreshTokenRequired
                    ) {
                        return Err(error.into());
                    }
                    return Err(matrix_sdk::HttpError::RefreshToken(refresh_error).into());
                }
                continue;
            }
            if !response.status().is_success() {
                return Err(refusal(MediaRefusal::Status(response.status().as_u16())));
            }
            return Ok(response);
        }
        unreachable!("the second download attempt always returns")
    }
}

async fn bounded_bytes(response: reqwest::Response, maximum: usize) -> Result<Vec<u8>, Error> {
    if response
        .content_length()
        .is_some_and(|n| n > maximum as u64)
    {
        return Err(refusal(MediaRefusal::TooLarge));
    }
    let mut stream = response.bytes_stream();
    let mut bytes = Vec::new();
    while let Some(chunk) = stream.next().await {
        let chunk = chunk.map_err(|_| media_error())?;
        if bytes.len().saturating_add(chunk.len()) > maximum {
            return Err(refusal(MediaRefusal::TooLarge));
        }
        bytes.extend_from_slice(&chunk);
    }
    Ok(bytes)
}
tokio::task_local! {
    /// A lower whole-file limit for SDK media requests made in this task.
    static FILE_LIMIT: usize;
}

/// Runs `future` with the whole files it requests through the SDK limited to
/// `limit` bytes, so it keeps the SDK's media cache, this client's connection
/// pool and its download slots.
pub(super) async fn with_file_limit<F: std::future::Future>(limit: usize, future: F) -> F::Output {
    FILE_LIMIT.scope(limit.min(MAX_MEDIA_BYTES), future).await
}

impl MediaFetcher for BoundedMediaFetcher {
    fn fetch_media_content<'a>(
        &'a self,
        client: &'a Client,
        request: &'a MediaRequestParameters,
    ) -> BoxFuture<'a, Result<Vec<u8>, Error>> {
        let limit = FILE_LIMIT
            .try_with(|limit| *limit)
            .unwrap_or(MAX_MEDIA_BYTES);
        Box::pin(self.fetch(client, request, limit))
    }
}

impl BoundedMediaFetcher {
    /// Reads a thumbnail of at most 1 MiB, or a whole file of at most
    /// `file_limit` bytes. A response that declares or sends more is refused.
    async fn fetch(
        &self,
        client: &Client,
        request: &MediaRequestParameters,
        file_limit: usize,
    ) -> Result<Vec<u8>, Error> {
        let _permit = self.slots.acquire().await.map_err(|_| media_error())?;
        // The HTTP timeout covers only the request; a refresh or other wait
        // in between could otherwise keep this slot until restart.
        tokio::time::timeout(
            MEDIA_SLOT_DEADLINE,
            self.fetch_in_slot(client, request, file_limit),
        )
        .await
        .map_err(|_| media_error())?
    }

    async fn fetch_in_slot(
        &self,
        client: &Client,
        request: &MediaRequestParameters,
        file_limit: usize,
    ) -> Result<Vec<u8>, Error> {
        {
            let uri = match &request.source {
                MediaSource::Plain(uri) => uri,
                MediaSource::Encrypted(file) => &file.url,
            };
            let (server, media_id) = uri.parts().map_err(|_| media_error())?;
            // Match SDK endpoint negotiation. Legacy servers have no
            // authenticated download endpoint, but requests still go only to
            // this account's homeserver, never the mxc origin directly.
            use matrix_sdk::ruma::api::{Metadata, client::authenticated_media};
            let versions = client.supported_versions().await?;
            let authenticated =
                authenticated_media::get_content::v1::Request::PATH_BUILDER.is_supported(&versions);
            let mut url = client.homeserver();
            let thumbnail = match (&request.format, &request.source) {
                (MediaFormat::Thumbnail(settings), MediaSource::Plain(_)) => Some(settings),
                _ => None,
            };
            let endpoint = if thumbnail.is_some() {
                "thumbnail"
            } else {
                "download"
            };
            let prefix = if authenticated {
                ["_matrix", "client", "v1", "media", endpoint]
            } else {
                ["_matrix", "media", "v3", endpoint, ""]
            };
            url.path_segments_mut()
                .map_err(|_| media_error())?
                .pop_if_empty()
                .extend(prefix.iter().filter(|part| !part.is_empty()).copied())
                .extend([server.as_str(), media_id]);
            let maximum = if let Some(settings) = thumbnail {
                url.query_pairs_mut()
                    .append_pair("width", &settings.width.to_string())
                    .append_pair("height", &settings.height.to_string())
                    .append_pair("method", settings.method.as_str());
                1024 * 1024
            } else {
                file_limit
            };
            let bytes =
                bounded_bytes(self.response(client, url, authenticated).await?, maximum).await?;
            if let MediaSource::Encrypted(file) = &request.source {
                let mut cursor = std::io::Cursor::new(bytes);
                let mut decryptor = matrix_sdk_crypto::AttachmentDecryptor::new(
                    &mut cursor,
                    file.as_ref().clone().into(),
                )?;
                let mut decrypted = Vec::new();
                decryptor.read_to_end(&mut decrypted)?;
                Ok(decrypted)
            } else {
                Ok(bytes)
            }
        }
    }
}

pub(super) fn attachment(
    content: &TimelineItemContent,
    state: Option<&EventSendState>,
    edit_id: Option<&str>,
) -> Option<Attachment> {
    if let Some(sticker) = content.as_sticker() {
        let value = sticker.content();
        let source = MediaSource::from(value.source.clone());
        let mime = value.info.mimetype.clone();
        return project_attachment(
            sticker_file_name(&value.body, mime.as_deref()),
            mime,
            value.info.size,
            true,
            &source,
            state,
            edit_id,
        );
    }
    let message = content.as_message()?;
    let (name, mime, size, image, source) = match message.msgtype() {
        MessageType::Image(value) => (
            value.filename(),
            value.info.as_ref().and_then(|i| i.mimetype.clone()),
            value.info.as_ref().and_then(|i| i.size),
            true,
            &value.source,
        ),
        MessageType::File(value) => (
            value.filename(),
            value.info.as_ref().and_then(|i| i.mimetype.clone()),
            value.info.as_ref().and_then(|i| i.size),
            false,
            &value.source,
        ),
        MessageType::Audio(value) => (
            value.filename(),
            value.info.as_ref().and_then(|i| i.mimetype.clone()),
            value.info.as_ref().and_then(|i| i.size),
            false,
            &value.source,
        ),
        MessageType::Video(value) => (
            value.filename(),
            value.info.as_ref().and_then(|i| i.mimetype.clone()),
            value.info.as_ref().and_then(|i| i.size),
            false,
            &value.source,
        ),
        _ => return None,
    };
    project_attachment(name.to_owned(), mime, size, image, source, state, edit_id)
}

/// A save-dialog name for a sticker: its description, without path
/// separators, plus an extension from its declared type.
fn sticker_file_name(body: &str, mime: Option<&str>) -> String {
    let stem: String = body
        .chars()
        .filter(|c| !c.is_control())
        .map(|c| {
            if matches!(c, '/' | '\\' | ':') {
                '_'
            } else {
                c
            }
        })
        .take(64)
        .collect();
    let stem = stem.trim();
    let stem = if stem.is_empty() { "sticker" } else { stem };
    let extension = match mime {
        Some("image/png") => ".png",
        Some("image/gif") => ".gif",
        Some("image/webp") => ".webp",
        Some("image/jpeg") => ".jpg",
        Some("image/apng") => ".png",
        _ => "",
    };
    format!("{stem}{extension}")
}

fn project_attachment(
    name: String,
    mime: Option<String>,
    size: Option<matrix_sdk::ruma::UInt>,
    image: bool,
    source: &MediaSource,
    state: Option<&EventSendState>,
    edit_id: Option<&str>,
) -> Option<Attachment> {
    let progress = match state {
        Some(EventSendState::NotSentYet {
            progress: Some(value),
        }) => Some(&value.progress),
        _ => None,
    };
    // Only an opaque digest crosses the ABI. MediaSource can contain attachment
    // keys; erase its temporary serialization and never expose it to Dart.
    let revision =
        Zeroizing::new(serde_json::to_vec(&(source, &name, &mime, &size, image, edit_id)).ok()?);
    let content_revision = format!("{:x}", Sha256::digest(revision.as_slice()));
    Some(Attachment {
        name: {
            let value: String = name
                .chars()
                .take(255)
                .map(|c| {
                    if c.is_control() || matches!(c, '/' | '\\') {
                        '_'
                    } else {
                        c
                    }
                })
                .collect();
            if matches!(value.trim(), "" | "." | "..") {
                "attachment".into()
            } else {
                value
            }
        },
        mime: mime.unwrap_or_else(|| "application/octet-stream".into()),
        size: size.map(u64::from).unwrap_or(0),
        image,
        encrypted: matches!(source, MediaSource::Encrypted(_)),
        transferred: progress.map(|p| p.current as u64).unwrap_or(0),
        total: progress.map(|p| p.total as u64).unwrap_or(0),
        content_revision,
    })
}

// Embedded reply details do not carry an edit event ID. Bind the quote to
// the exact image content (including both media sources) in either SDK view.
pub(super) fn reply_image(content: &TimelineItemContent) -> Option<Attachment> {
    let encoded = if let Some(sticker) = content.as_sticker() {
        Zeroizing::new(serde_json::to_vec(sticker.content()).ok()?)
    } else {
        let MessageType::Image(image) = content.as_message()?.msgtype() else {
            return None;
        };
        Zeroizing::new(serde_json::to_vec(image).ok()?)
    };
    let mut projected = attachment(content, None, None)?;
    projected.content_revision = format!("reply:{:x}", Sha256::digest(encoded.as_slice()));
    Some(projected)
}

pub(super) struct ResolvedAttachment {
    pub(super) original: MediaRequestParameters,
    thumbnail: Option<MediaRequestParameters>,
    metadata: Attachment,
}

struct CanonicalMedia {
    content: TimelineItemContent,
    authenticity: Authenticity,
    edit_id: Option<String>,
    thread_root: Option<String>,
}

enum MediaResolutionError {
    Revision(RevisionFailure),
    Request(CoreError),
}

enum RevisionFailure {
    OversizedChunk,
    InvalidCursor,
    TooManyPages,
}

impl MediaResolutionError {
    fn into_core_error(self) -> CoreError {
        match self {
            Self::Request(error) => error,
            Self::Revision(failure) => CoreError::invalid(match failure {
                RevisionFailure::OversizedChunk => {
                    "The server returned too many attachment revisions."
                }
                RevisionFailure::InvalidCursor => {
                    "The server returned an invalid attachment revision cursor."
                }
                RevisionFailure::TooManyPages => {
                    "This attachment has too many revisions to load safely."
                }
            }),
        }
    }
}

pub(super) fn original_message(event: &TimelineEvent) -> Option<OriginalSyncRoomMessageEvent> {
    let AnySyncTimelineEvent::MessageLike(AnySyncMessageLikeEvent::RoomMessage(
        SyncRoomMessageEvent::Original(message),
    )) = event.raw().deserialize().ok()?
    else {
        return None;
    };
    if matches!(message.content.relates_to, Some(Relation::Replacement(_))) {
        return None;
    }
    Some(message)
}

fn is_original_message(event: &TimelineEvent) -> bool {
    original_message(event).is_some()
}

/// Resolve edits through SDK-decrypted, room-scoped relations and the exact
/// validator used by the SDK timeline. A replacement is never a gallery item.
/// Relations have topological ordering, which is not replacement ordering.
/// Choose the greatest raw server timestamp, breaking ties by event ID, across
/// every returned page. Reject incomplete traversal rather than serve old media.
async fn canonical_media(
    room: &Room,
    original: TimelineEvent,
    resolve_revisions: bool,
) -> Result<Option<CanonicalMedia>, MediaResolutionError> {
    let authenticity = super::presentation::event_authenticity(&original, room);
    let Some(content) = TimelineItemContent::from_event(room, original.clone()).await else {
        return Ok(None);
    };
    if content.is_unable_to_decrypt() {
        return Ok(Some(CanonicalMedia {
            content,
            authenticity,
            edit_id: None,
            thread_root: None,
        }));
    }
    // Stickers cannot be edited, so there are no revisions to resolve.
    if content.is_sticker() {
        let thread_root = match original.raw().deserialize() {
            Ok(AnySyncTimelineEvent::MessageLike(AnySyncMessageLikeEvent::Sticker(
                SyncMessageLikeEvent::Original(sticker),
            ))) => match sticker.content.relates_to {
                Some(Relation::Thread(thread)) => Some(thread.event_id.to_string()),
                _ => None,
            },
            _ => None,
        };
        return Ok(Some(CanonicalMedia {
            content,
            authenticity,
            edit_id: None,
            thread_root,
        }));
    }
    let Some(message) = original_message(&original) else {
        return Ok(None);
    };
    // The context-free SDK content projection omits thread metadata. Keep the
    // validated original relation: a replacement cannot move a message between
    // threads, even if its new content includes another relation.
    let thread_root = match message.content.relates_to {
        Some(Relation::Thread(thread)) => Some(thread.event_id.to_string()),
        _ => None,
    };
    let Some(id) = original.event_id() else {
        return Ok(None);
    };
    // Only a complete, fresh reverse-relation query can bypass this lookup.
    // Downloads always resolve revisions again before checking their identity.
    if !resolve_revisions {
        return Ok(Some(CanonicalMedia {
            content,
            authenticity,
            edit_id: None,
            thread_root,
        }));
    }
    let mut from = None;
    let mut cursors = HashSet::new();
    let mut newest: Option<((u64, String), CanonicalMedia)> = None;
    for _ in 0..8 {
        let result = room
            .relations(
                id.to_owned(),
                RelationsOptions {
                    from,
                    limit: Some(64u8.into()),
                    include_relations: IncludeRelations::RelationsOfType(RelationType::Replacement),
                    ..Default::default()
                },
            )
            .await
            .map_err(|_| {
                MediaResolutionError::Request(CoreError::new(
                    CoreErrorKind::Network,
                    "Could not check the latest attachment revision. Retry loading media.",
                    true,
                ))
            })?;
        if result.chunk.len() > 64 {
            return Err(MediaResolutionError::Revision(
                RevisionFailure::OversizedChunk,
            ));
        }
        for edit in result.chunk {
            let (Ok(Some(timestamp)), Some(edit_id)) = (
                edit.raw().get_field::<u64>("origin_server_ts"),
                edit.event_id(),
            ) else {
                continue;
            };
            let order = (timestamp, edit_id.to_string());
            if newest
                .as_ref()
                .is_some_and(|(current, _)| current >= &order)
            {
                continue;
            }
            // Do not show older plaintext when the most recent same-sender
            // replacement is still awaiting its SDK decryption keys.
            if edit.kind.is_utd() && edit.sender() == original.sender() {
                let Some(content) = TimelineItemContent::from_event(room, edit).await else {
                    continue;
                };
                newest = Some((
                    order,
                    CanonicalMedia {
                        content,
                        authenticity,
                        edit_id: None,
                        thread_root: thread_root.clone(),
                    },
                ));
                continue;
            }
            if check_validity_of_replacement_events(
                original.raw(),
                original.encryption_info().map(|value| &**value),
                edit.raw(),
                edit.encryption_info().map(|value| &**value),
            )
            .is_err()
            {
                continue;
            }
            let Some(content) = TimelineItemContent::from_event(room, edit.clone()).await else {
                continue;
            };
            if content.as_message().is_none() {
                continue;
            }
            newest = Some((
                order,
                CanonicalMedia {
                    content,
                    authenticity: super::presentation::event_authenticity(&edit, room),
                    edit_id: edit.event_id().map(ToString::to_string),
                    thread_root: thread_root.clone(),
                },
            ));
        }
        match result.next_batch_token {
            None => {
                return Ok(Some(newest.map(|(_, media)| media).unwrap_or(
                    CanonicalMedia {
                        content,
                        authenticity,
                        edit_id: None,
                        thread_root,
                    },
                )));
            }
            Some(token)
                if !token.is_empty() && token.len() <= 4096 && cursors.insert(token.clone()) =>
            {
                from = Some(token)
            }
            _ => {
                return Err(MediaResolutionError::Revision(
                    RevisionFailure::InvalidCursor,
                ));
            }
        }
    }
    Err(MediaResolutionError::Revision(
        RevisionFailure::TooManyPages,
    ))
}

impl ChatSession {
    /// One bounded server history page, decrypted by the SDK. This does not
    /// move the active timeline or any read receipt, or download media bytes.
    pub async fn room_media(
        &self,
        room_id: String,
        from: Option<String>,
    ) -> Result<RoomMediaPage, CoreError> {
        self.ensure_open()?;
        if from
            .as_ref()
            .is_some_and(|v| v.len() > 4096 || v.is_empty())
        {
            return Err(CoreError::invalid("Invalid media history cursor."));
        }
        let room = self.room(&room_id)?;
        let mut options = matrix_sdk::room::MessagesOptions::backward().from(from.as_deref());
        options.limit = 100u32.into();
        // Encrypted attachments cannot be filtered by URL on the server. A
        // sticker keeps its own type unless the room encrypts it.
        options.filter.types = Some(vec![
            "m.room.message".into(),
            "m.room.encrypted".into(),
            "m.sticker".into(),
        ]);
        let response = room.messages(options).await.map_err(|_| {
            CoreError::new(
                CoreErrorKind::Network,
                "Could not load media history. Check your connection and retry.",
                true,
            )
        })?;
        self.ensure_open()?;
        if response.chunk.len() > 100 {
            return Err(CoreError::invalid(
                "The server returned an oversized history page.",
            ));
        }
        let originals = response
            .chunk
            .iter()
            .filter(|event| is_original_message(event))
            .filter_map(|event| event.event_id().map(ToOwned::to_owned))
            .collect();
        let unedited = edit_filter::unedited_events(
            &room,
            from.as_deref(),
            response.end.as_deref(),
            &originals,
        )
        .await;
        self.ensure_open()?;
        let mut page = RoomMediaPage {
            scanned: response.chunk.len() as u32,
            next_batch: response.end.filter(|token| token != &response.start),
            items: Vec::new(),
            missing_keys: 0,
            skipped_items: 0,
        };
        // Keep request concurrency independent of the 100-event page size.
        let mut candidates = stream::iter(response.chunk)
            .map(|event| {
                let room = room.clone();
                let resolve_revisions = event.event_id().is_none_or(|id| !unedited.contains(id));
                async move {
                    let (Some(id), Some(sender), Some(time)) =
                        (event.event_id(), event.sender(), event.timestamp())
                    else {
                        return Ok((None, false));
                    };
                    let event_id = id.to_string();
                    let timestamp_ms = u64::from(time.get()).min(i64::MAX as u64) as i64;
                    let Some(resolved) = canonical_media(&room, event, resolve_revisions).await?
                    else {
                        return Ok((None, false));
                    };
                    if resolved.content.is_unable_to_decrypt() {
                        return Ok((None, true));
                    }
                    let Some(file) =
                        attachment(&resolved.content, None, resolved.edit_id.as_deref())
                    else {
                        return Ok((None, false));
                    };
                    let name = super::presentation::sender_name(&room, &sender).await;
                    Ok::<_, MediaResolutionError>((
                        Some(RoomMediaItem {
                            authenticity: resolved.authenticity,
                            event_id,
                            sender_id: sender.to_string(),
                            sender_name: name,
                            timestamp_ms,
                            attachment: file,
                            thread_root: resolved.thread_root,
                        }),
                        false,
                    ))
                }
            })
            .buffered(2);
        while let Some(candidate) = candidates.next().await {
            self.ensure_open()?;
            let (item, missing_keys) = match candidate {
                Ok(value) => value,
                // These bounded checks permanently reject this candidate, not
                // the history page. Never substitute its unchecked original.
                Err(MediaResolutionError::Revision(_)) => {
                    page.skipped_items += 1;
                    continue;
                }
                // Transport, session and other SDK request failures leave the
                // entire page retryable at its original history cursor.
                Err(MediaResolutionError::Request(error)) => return Err(error),
            };
            if missing_keys {
                page.missing_keys += 1;
            }
            if let Some(item) = item {
                page.items.push(item);
            }
        }
        Ok(page)
    }

    pub async fn send_attachment(
        &self,
        room_id: String,
        name: String,
        mime: String,
        bytes: Vec<u8>,
    ) -> Result<(), CoreError> {
        self.send_attachment_to(room_id, name, mime, bytes, None)
            .await
    }

    pub async fn send_thread_attachment(
        &self,
        room_id: String,
        root: String,
        name: String,
        mime: String,
        bytes: Vec<u8>,
    ) -> Result<(), CoreError> {
        self.send_attachment_to(room_id, name, mime, bytes, Some(root))
            .await
    }

    async fn send_attachment_to(
        &self,
        room_id: String,
        name: String,
        mime: String,
        bytes: Vec<u8>,
        root: Option<String>,
    ) -> Result<(), CoreError> {
        if bytes.is_empty()
            || bytes.len() > MAX_MEDIA_BYTES
            || name.is_empty()
            || name.len() > 255
            || name
                .chars()
                .any(|c| c.is_control() || c == '/' || c == '\\')
        {
            return Err(CoreError::invalid(
                "Choose a file with a valid name, between 1 byte and 16 MiB.",
            ));
        }
        let content_type: mime::Mime = mime
            .parse()
            .map_err(|_| CoreError::invalid("Invalid attachment content type."))?;
        let _guard = self.lock_room(&room_id).await?;
        self.ensure_open()?;
        let room = self.room(&room_id)?;
        let size = (bytes.len() as u32).into();
        let info = if content_type.type_() == mime::IMAGE {
            AttachmentInfo::Image(super::media_transfer::image_upload_info(size, &bytes))
        } else if content_type.type_() == mime::AUDIO {
            AttachmentInfo::Audio(BaseAudioInfo {
                size: Some(size),
                ..Default::default()
            })
        } else if content_type.type_() == mime::VIDEO {
            AttachmentInfo::Video(BaseVideoInfo {
                size: Some(size),
                ..Default::default()
            })
        } else {
            AttachmentInfo::File(BaseFileInfo { size: Some(size) })
        };
        if let Some(root) = root {
            let timeline = self.selected_thread(&room_id, &root).await?;
            timeline
                .send_attachment(
                    matrix_sdk_ui::timeline::AttachmentSource::Data {
                        bytes,
                        filename: name,
                    },
                    content_type,
                    matrix_sdk_ui::timeline::AttachmentConfig {
                        info: Some(info),
                        ..Default::default()
                    },
                )
                .use_send_queue()
                .await
                .map_err(|_| {
                    CoreError::new(
                        CoreErrorKind::Storage,
                        "Could not queue this thread attachment. Try again.",
                        true,
                    )
                })?;
            return Ok(());
        }
        room.send_queue()
            .send_attachment(
                name,
                content_type,
                bytes,
                AttachmentConfig::new().info(info),
            )
            .await
            .map_err(|_| {
                CoreError::new(
                    CoreErrorKind::Storage,
                    "Could not queue this attachment. Try again.",
                    true,
                )
            })?;
        Ok(())
    }

    pub async fn download_attachment(
        &self,
        room_id: String,
        row_id: String,
    ) -> Result<Vec<u8>, CoreError> {
        self.download_attachment_at_revision(room_id, row_id, None)
            .await
    }

    pub async fn download_attachment_at_revision(
        &self,
        room_id: String,
        row_id: String,
        expected_revision: Option<String>,
    ) -> Result<Vec<u8>, CoreError> {
        let ResolvedAttachment {
            original: request,
            metadata: projected,
            ..
        } = self
            .attachment_request(room_id, row_id, expected_revision)
            .await?;
        let media = self.client.media();
        let cached_size = media
            .chunked_media_size(&request)
            .await
            .map_err(super::media_transfer::transfer_error)?;
        if projected.size > MAX_MEDIA_BYTES as u64
            || cached_size.is_some_and(|size| size > MAX_MEDIA_BYTES as u64)
        {
            return Err(CoreError::invalid(
                "This attachment exceeds the in-app preview limit. Save the original file instead.",
            ));
        }
        if let Some(size) = cached_size {
            let size = size as usize;
            let mut bytes = Vec::with_capacity(size);
            while bytes.len() < size {
                let count = (size - bytes.len()).min(super::media_transfer::CHUNK_BYTES);
                let chunk = media
                    .read_chunked_media(&request, bytes.len() as u64, count)
                    .await
                    .map_err(super::media_transfer::transfer_error)?
                    .filter(|chunk| !chunk.is_empty() && chunk.len() <= count)
                    .ok_or_else(|| {
                        CoreError::invalid("The cached attachment changed. Reload its preview.")
                    })?;
                bytes.extend_from_slice(&chunk);
            }
            return Ok(bytes);
        }
        media.get_media_content(&request, true).await
            .map_err(|error| {
                if super::session::session_token_is_invalid(&error) {
                    CoreError::new(CoreErrorKind::SessionExpired, "Your session has expired. Sign in again before downloading attachments.", false)
                } else {
                    CoreError::new(CoreErrorKind::Network, "Could not download or verify this attachment. Check your connection and retry; it may also be unavailable or too large for an in-app preview.", true)
                }
            })
    }

    pub async fn reply_image_thumbnail(
        &self,
        room_id: String,
        event_id: String,
        revision: String,
    ) -> Result<Option<Vec<u8>>, CoreError> {
        let resolved = self
            .attachment_request(room_id, event_id, Some(revision))
            .await?;
        let Some(request) = resolved.thumbnail else {
            return Ok(None);
        };
        // A thumbnail file that the sender chose is still only a preview:
        // never download or cache more of it than the preview limit.
        let bytes = with_file_limit(
            1024 * 1024,
            self.client.media().get_media_content(&request, true),
        )
        .await
        .map_err(|_| CoreError::invalid("Could not load the image thumbnail."))?;
        Ok((bytes.len() <= 1024 * 1024).then_some(bytes))
    }

    pub(super) async fn attachment_request(
        &self,
        room_id: String,
        row_id: String,
        expected_revision: Option<String>,
    ) -> Result<ResolvedAttachment, CoreError> {
        self.ensure_open()?;
        let room = self.room(&room_id)?;
        let (content, edit_id) = if let Ok((_, item)) = self.message_target(&room_id, &row_id).await
        {
            (
                item.content().clone(),
                item.latest_edit_json()
                    .and_then(|raw| raw.get_field::<String>("event_id").ok().flatten()),
            )
        } else {
            // A gallery entry can be outside every retained timeline window.
            // Fetch its current SDK-decrypted event, including redaction state.
            let id = EventId::parse(row_id)
                .map_err(|_| CoreError::invalid("This attachment is no longer available."))?;
            let event = room.event(&id, None).await.map_err(|_| {
                CoreError::new(
                    CoreErrorKind::Network,
                    "Could not load this attachment message. Try again.",
                    true,
                )
            })?;
            let resolved = canonical_media(&room, event, true)
                .await
                .map_err(MediaResolutionError::into_core_error)?
                .ok_or_else(|| CoreError::invalid("This attachment is no longer available."))?;
            (resolved.content, resolved.edit_id)
        };
        let projected = if expected_revision
            .as_deref()
            .is_some_and(|key| key.starts_with("reply:"))
        {
            reply_image(&content)
        } else {
            attachment(&content, None, edit_id.as_deref())
        }
        .ok_or_else(|| CoreError::invalid("This attachment is no longer available."))?;
        if expected_revision
            .as_ref()
            .is_some_and(|expected| expected != &projected.content_revision)
        {
            return Err(CoreError::invalid(
                "This attachment changed. Load its current revision before saving.",
            ));
        }
        let (source, image_info) = if let Some(sticker) = content.as_sticker() {
            let value = sticker.content();
            (MediaSource::from(value.source.clone()), Some(&value.info))
        } else {
            let message = content
                .as_message()
                .ok_or_else(|| CoreError::invalid("This attachment is no longer available."))?;
            match message.msgtype() {
                MessageType::Image(value) => (value.source.clone(), value.info.as_deref()),
                MessageType::File(value) => (value.source.clone(), None),
                MessageType::Audio(value) => (value.source.clone(), None),
                MessageType::Video(value) => (value.source.clone(), None),
                _ => {
                    return Err(CoreError::invalid(
                        "This message has no downloadable attachment.",
                    ));
                }
            }
        };
        let thumbnail = if projected.image {
            if let Some(thumbnail) = image_info.and_then(|i| i.thumbnail_source.as_ref()) {
                Some(MediaRequestParameters {
                    source: thumbnail.clone(),
                    format: MediaFormat::File,
                })
            } else if matches!(source, MediaSource::Plain(_)) {
                Some(MediaRequestParameters {
                    source: source.clone(),
                    format: MediaFormat::Thumbnail(matrix_sdk::media::MediaThumbnailSettings::new(
                        192u32.into(),
                        144u32.into(),
                    )),
                })
            } else {
                None
            }
        } else {
            None
        };
        Ok(ResolvedAttachment {
            original: MediaRequestParameters {
                source,
                format: MediaFormat::File,
            },
            metadata: projected,
            thumbnail,
        })
    }
}

#[cfg(test)]
#[path = "media_tests.rs"]
mod tests;

#[cfg(test)]
#[path = "media_gallery_tests.rs"]
mod gallery_tests;
