//! Opaque, bounded attachment transfers backed by the SDK's protected cache.
use std::{
    io::{self, Read},
    sync::{
        Arc, Weak,
        atomic::{AtomicBool, AtomicU64, Ordering},
    },
};

use futures_util::StreamExt;
use matrix_sdk::{
    Client,
    attachment::{
        AttachmentConfig, AttachmentInfo, BaseAudioInfo, BaseFileInfo, BaseImageInfo, BaseVideoInfo,
    },
    media::MediaRequestParameters,
    room::reply::{EnforceThread, Reply},
    ruma::{
        EventId, OwnedEventId, UInt,
        events::room::{
            MediaSource,
            message::{AddMentions, ReplyWithinThread},
        },
    },
};
use tokio::sync::{Mutex, Semaphore, mpsc};
use tokio_util::sync::CancellationToken;
use zeroize::Zeroizing;

use super::{
    session::ChatSession,
    types::{CoreError, CoreErrorKind},
};

pub const CHUNK_BYTES: usize = 256 * 1024;
// A single protected-cache chunk is enough for ordinary image headers.
// Unknown formats and headers beyond this boundary keep their original file.
pub(super) fn image_upload_info(size: UInt, bytes: &[u8]) -> BaseImageInfo {
    let header = &bytes[..bytes.len().min(CHUNK_BYTES)];
    // Matrix w and h are the displayed size; a JPEG's frame is turned by its
    // Exif orientation. An orientation that cannot be read keeps the frame's.
    let dimensions = imagesize::blob_size(header)
        .ok()
        .and_then(|image| {
            Some((
                u32::try_from(image.width).ok()?,
                u32::try_from(image.height).ok()?,
            ))
        })
        .filter(|(width, height)| *width != 0 && *height != 0)
        .map(|(width, height)| {
            if jpeg_transposed(header) {
                (height, width)
            } else {
                (width, height)
            }
        });
    BaseImageInfo {
        size: Some(size),
        width: dimensions.map(|(width, _)| width.into()),
        height: dimensions.map(|(_, height)| height.into()),
        ..Default::default()
    }
}

/// Whether a JPEG's Exif orientation is read as 5 to 8, which turns its frame
/// a quarter, so it is displayed with its width and height swapped. Other
/// images, and orientations that cannot be read, keep the frame's size.
fn jpeg_transposed(bytes: &[u8]) -> bool {
    matches!(jpeg_orientation(bytes), Some(5..=8))
}

/// The orientation in a JPEG's Exif, an APP1 segment ahead of its frame
/// header and scan.
fn jpeg_orientation(bytes: &[u8]) -> Option<u16> {
    let mut rest = bytes.strip_prefix(&[0xFF, 0xD8])?;
    loop {
        // Any number of 0xFF fill bytes may come before a marker.
        while let [0xFF, 0xFF, ..] = rest {
            rest = &rest[1..];
        }
        let [0xFF, marker, high, low, ..] = *rest else {
            return None;
        };
        let frame = (0xC0..=0xCF).contains(&marker) && ![0xC4, 0xC8, 0xCC].contains(&marker);
        if marker == 0xDA || frame {
            return None;
        }
        let end = 2 + usize::from(u16::from_be_bytes([high, low]));
        let segment = rest.get(4..end)?;
        if marker == 0xE1
            && let Some(tiff) = segment.strip_prefix(b"Exif\0\0")
        {
            return exif_orientation(tiff);
        }
        rest = &rest[end..];
    }
}

/// The Orientation tag (0x0112) in the first image directory of an Exif TIFF
/// block, 1 when it has none.
fn exif_orientation(tiff: &[u8]) -> Option<u16> {
    let big = match tiff.get(..4)? {
        b"MM\0*" => true,
        b"II*\0" => false,
        _ => return None,
    };
    let number = |at: usize, length: usize| {
        let bytes = tiff.get(at..at.checked_add(length)?)?;
        let fold = |value: u32, byte: &u8| value << 8 | u32::from(*byte);
        Some(if big {
            bytes.iter().fold(0, fold)
        } else {
            bytes.iter().rev().fold(0, fold)
        })
    };
    let directory = usize::try_from(number(4, 4)?).ok()?;
    for index in 0..number(directory, 2)? as usize {
        let entry = directory.checked_add(2 + index * 12)?;
        if number(entry, 2)? == 0x0112 {
            // A SHORT, stored at the start of the entry's value field.
            if number(entry + 2, 2)? != 3 {
                return None;
            }
            return u16::try_from(number(entry + 8, 2)?).ok();
        }
    }
    Some(1)
}

static DOWNLOAD_SLOTS: Semaphore = Semaphore::const_new(2);

pub(super) fn transfer_error(error: matrix_sdk::Error) -> CoreError {
    if super::session::session_token_is_invalid(&error) {
        CoreError::new(
            CoreErrorKind::SessionExpired,
            "Your session has expired. Sign in again before transferring attachments.",
            false,
        )
    } else if let matrix_sdk::Error::Media(matrix_sdk::media::MediaError::MediaTooLargeToUpload {
        max,
        ..
    }) = error
    {
        CoreError::invalid(&format!(
            "This homeserver accepts attachments up to {max} bytes."
        ))
    } else if matches!(error, matrix_sdk::Error::MediaStore(_)) {
        CoreError::new(
            CoreErrorKind::Storage,
            "Could not store this attachment securely. Check available disk space and retry.",
            true,
        )
    } else {
        CoreError::new(
            CoreErrorKind::Network,
            "Could not transfer or verify this attachment. Check the connection and try again.",
            true,
        )
    }
}

struct Upload {
    session: Weak<ChatSession>,
    room_id: String,
    name: String,
    mime: mime::Mime,
    reply: Option<OwnedEventId>,
}

pub struct AttachmentTransfer {
    client: Client,
    request: MediaRequestParameters,
    size: AtomicU64,
    upload: Mutex<Option<Upload>>,
    stop: CancellationToken,
    retained: AtomicBool,
    closed: AtomicBool,
}

impl AttachmentTransfer {
    fn new(
        client: Client,
        request: MediaRequestParameters,
        stop: CancellationToken,
        size: u64,
        upload: Option<Upload>,
        retained: bool,
    ) -> Self {
        Self {
            client,
            request,
            size: AtomicU64::new(size),
            upload: Mutex::new(upload),
            stop,
            retained: AtomicBool::new(retained),
            closed: AtomicBool::new(false),
        }
    }
    pub fn size(&self) -> u64 {
        self.size.load(Ordering::Acquire)
    }
    fn ensure_open(&self) -> Result<(), CoreError> {
        if self.stop.is_cancelled() || self.closed.load(Ordering::Acquire) {
            Err(CoreError::new(
                CoreErrorKind::Closed,
                "This attachment transfer is closed.",
                false,
            ))
        } else {
            Ok(())
        }
    }
    pub async fn write(&self, offset: u64, bytes: Vec<u8>) -> Result<(), CoreError> {
        self.ensure_open()?;
        let upload = self.upload.lock().await;
        if upload.is_none()
            || bytes.is_empty()
            || bytes.len() > CHUNK_BYTES
            || offset > self.size()
            || bytes.len() as u64 > self.size() - offset
        {
            return Err(CoreError::invalid("Invalid attachment chunk."));
        }
        self.client
            .media()
            .write_chunked_upload(&self.request, offset, bytes)
            .await
            .map_err(transfer_error)
    }
    pub async fn enqueue(&self, caption: Option<String>) -> Result<(), CoreError> {
        self.ensure_open()?;
        let mut upload = self.upload.lock().await;
        let value = upload
            .take()
            .ok_or_else(|| CoreError::invalid("This attachment is already queued."))?;
        let size = self
            .client
            .media()
            .finish_chunked_upload(&self.request)
            .await
            .map_err(transfer_error)?;
        let size = UInt::new(size).ok_or_else(|| CoreError::invalid("Invalid attachment size."))?;
        let info = if value.mime.type_() == mime::IMAGE {
            AttachmentInfo::Image(self.staged_image_info(size).await?)
        } else if value.mime.type_() == mime::AUDIO {
            AttachmentInfo::Audio(BaseAudioInfo {
                size: Some(size),
                ..Default::default()
            })
        } else if value.mime.type_() == mime::VIDEO {
            AttachmentInfo::Video(BaseVideoInfo {
                size: Some(size),
                ..Default::default()
            })
        } else {
            AttachmentInfo::File(BaseFileInfo { size: Some(size) })
        };
        let reply = value.reply.map(|event_id| Reply {
            event_id,
            enforce_thread: EnforceThread::Threaded(ReplyWithinThread::No),
            add_mentions: AddMentions::Yes,
        });
        let session = value.session.upgrade().ok_or_else(|| {
            CoreError::new(
                CoreErrorKind::Closed,
                "This session has been closed.",
                false,
            )
        })?;
        let _room_guard = session.lock_room(&value.room_id).await?;
        self.ensure_open()?;
        let room = session.room(&value.room_id)?;
        let mut config = AttachmentConfig::new().info(info).reply(reply);
        if let Some(caption) = caption {
            let content = super::room_directory::composed_content(&room, caption, false).await?;
            if let matrix_sdk::ruma::events::room::message::MessageType::Text(text) =
                content.msgtype
            {
                config = config.caption(Some(text)).mentions(content.mentions);
            }
        }
        // From this point the SDK owns both enqueue completion and ambiguity
        // after a store error. Cancellation must never delete durable queue data.
        self.retained.store(true, Ordering::Release);
        room.send_queue()
            .send_attachment_from_cache(value.name, value.mime, self.request.clone(), config)
            .await
            .map_err(|_| {
                CoreError::new(
                    CoreErrorKind::Storage,
                    "Could not queue this attachment. Check local storage and try again.",
                    true,
                )
            })?;
        Ok(())
    }
    async fn staged_image_info(&self, size: UInt) -> Result<BaseImageInfo, CoreError> {
        let limit = self.size().min(CHUNK_BYTES as u64) as usize;
        let mut prefix = Zeroizing::new(Vec::new());
        let mut probe_at = 12;
        // Small stream chunks can split a header. Bound both store operations
        // and bytes; metadata is optional for unrecognized or oversized headers.
        for _ in 0..32 {
            let offset = prefix.len();
            if offset >= limit {
                break;
            }
            let chunk = Zeroizing::new(self.read(offset as u64, (limit - offset) as u32).await?);
            if chunk.is_empty() {
                break;
            }
            prefix.extend_from_slice(&chunk);
            if prefix.len() >= probe_at {
                let info = image_upload_info(size, &prefix);
                if info.width.is_some() {
                    return Ok(info);
                }
                probe_at = prefix.len() * 2;
            }
        }
        Ok(image_upload_info(size, &prefix))
    }

    pub async fn read(&self, offset: u64, length: u32) -> Result<Vec<u8>, CoreError> {
        self.ensure_open()?;
        if length == 0 || length as usize > CHUNK_BYTES || offset >= self.size() {
            return Err(CoreError::invalid("Invalid attachment read range."));
        }
        self.client
            .media()
            .read_chunked_media(&self.request, offset, length as usize)
            .await
            .map_err(transfer_error)?
            .ok_or_else(|| CoreError::invalid("This attachment is no longer available."))
    }
    pub async fn cancel(&self) {
        if self.closed.swap(true, Ordering::AcqRel) {
            return;
        }
        // An enqueue already publishing to the SDK owns the final retention decision.
        let _upload = self.upload.lock().await;
        if !self.retained.load(Ordering::Acquire) {
            let _ = self
                .client
                .media()
                .cancel_chunked_upload(&self.request)
                .await;
        }
    }
}
impl Drop for AttachmentTransfer {
    fn drop(&mut self) {
        if !self.closed.load(Ordering::Acquire)
            && !self.retained.load(Ordering::Acquire)
            && let Ok(runtime) = tokio::runtime::Handle::try_current()
        {
            let client = self.client.clone();
            let request = self.request.clone();
            runtime.spawn(async move {
                let _ = client.media().cancel_chunked_upload(&request).await;
            });
        }
    }
}

impl ChatSession {
    pub async fn begin_attachment_upload(
        self: &Arc<Self>,
        room_id: String,
        name: String,
        mime: String,
        size: u64,
        root: Option<String>,
    ) -> Result<AttachmentTransfer, CoreError> {
        self.ensure_open()?;
        if size == 0
            || name.is_empty()
            || name.len() > 255
            || name
                .chars()
                .any(|c| c.is_control() || c == '/' || c == '\\')
        {
            return Err(CoreError::invalid(
                "Choose a nonempty file with a valid name.",
            ));
        }
        let mime = mime
            .parse::<mime::Mime>()
            .map_err(|_| CoreError::invalid("Invalid attachment content type."))?;
        self.room(&room_id)?;
        let reply = if let Some(root) = root {
            let root_id =
                EventId::parse(&root).map_err(|_| CoreError::invalid("Invalid thread."))?;
            let timeline = self.selected_thread(&room_id, &root).await?;
            let latest = timeline.items().await.iter().rev().find_map(|item| {
                item.as_event()
                    .and_then(|event| event.event_id())
                    .map(ToOwned::to_owned)
            });
            Some(latest.unwrap_or(root_id))
        } else {
            None
        };
        let request = self
            .client
            .media()
            .begin_chunked_upload(size)
            .await
            .map_err(transfer_error)?;
        Ok(AttachmentTransfer::new(
            self.client.clone(),
            request,
            self.stop.clone(),
            size,
            Some(Upload {
                session: Arc::downgrade(self),
                room_id,
                name,
                mime,
                reply,
            }),
            false,
        ))
    }

    pub async fn begin_attachment_download(
        &self,
        room: String,
        row: String,
        revision: Option<String>,
    ) -> Result<AttachmentTransfer, CoreError> {
        let source = self.attachment_request(room, row, revision).await?.original;
        if let Some(size) = self
            .client
            .media()
            .chunked_media_size(&source)
            .await
            .map_err(transfer_error)?
        {
            return Ok(AttachmentTransfer::new(
                self.client.clone(),
                source,
                self.stop.clone(),
                size,
                None,
                true,
            ));
        }
        let request = self
            .client
            .media()
            .begin_chunked_media(None)
            .await
            .map_err(transfer_error)?;
        let transfer = AttachmentTransfer::new(
            self.client.clone(),
            request,
            self.stop.clone(),
            0,
            None,
            false,
        );
        // Existing bounded cache objects remain useful offline, including old
        // queued media created before streamed transfers were available.
        let cached = self
            .client
            .media_store()
            .lock()
            .await
            .map_err(|_| {
                CoreError::new(
                    CoreErrorKind::Storage,
                    "Could not open the attachment cache.",
                    true,
                )
            })?
            .get_media_content(&source)
            .await
            .map_err(|_| {
                CoreError::new(
                    CoreErrorKind::Storage,
                    "Could not read the attachment cache.",
                    true,
                )
            })?;
        if let Some(bytes) = cached {
            for (index, chunk) in bytes.chunks(CHUNK_BYTES).enumerate() {
                transfer
                    .client
                    .media()
                    .write_chunked_upload(
                        &transfer.request,
                        (index * CHUNK_BYTES) as u64,
                        chunk.to_vec(),
                    )
                    .await
                    .map_err(transfer_error)?;
            }
        } else {
            tokio::time::timeout(
                std::time::Duration::from_secs(60 * 60),
                download_into(&transfer, source),
            )
            .await
            .map_err(|_| {
                CoreError::new(
                    CoreErrorKind::Network,
                    "Attachment download timed out.",
                    true,
                )
            })??;
        }
        let size = transfer
            .client
            .media()
            .finish_chunked_upload(&transfer.request)
            .await
            .map_err(transfer_error)?;
        transfer.size.store(size, Ordering::Release);
        Ok(transfer)
    }
}

struct ChannelReader {
    input: mpsc::Receiver<io::Result<Vec<u8>>>,
    current: io::Cursor<Zeroizing<Vec<u8>>>,
}
impl Read for ChannelReader {
    fn read(&mut self, buffer: &mut [u8]) -> io::Result<usize> {
        if buffer.is_empty() {
            return Ok(0);
        }
        loop {
            let read = self.current.read(buffer)?;
            if read > 0 {
                return Ok(read);
            }
            match self.input.blocking_recv() {
                Some(Ok(bytes)) => self.current = io::Cursor::new(Zeroizing::new(bytes)),
                Some(Err(error)) => return Err(error),
                None => return Ok(0),
            }
        }
    }
}

/// Saved attachments are streamed to disk, but never beyond 4 GiB.
const MAX_SAVE_BYTES: u64 = 4 * 1024 * 1024 * 1024;

fn too_large_to_save() -> CoreError {
    CoreError::invalid("Attachments larger than 4 GiB cannot be saved.")
}

async fn download_into(
    transfer: &AttachmentTransfer,
    source: MediaRequestParameters,
) -> Result<(), CoreError> {
    let _permit = DOWNLOAD_SLOTS
        .acquire()
        .await
        .map_err(|_| CoreError::invalid("Attachment downloads are closed."))?;
    let client = &transfer.client;
    let uri = match &source.source {
        MediaSource::Plain(uri) => uri,
        MediaSource::Encrypted(file) => &file.url,
    };
    let (server, id) = uri
        .parts()
        .map_err(|_| CoreError::invalid("Invalid attachment address."))?;
    use matrix_sdk::ruma::api::{Metadata, client::authenticated_media};
    let versions = client
        .supported_versions()
        .await
        .map_err(|error| transfer_error(error.into()))?;
    let authenticated =
        authenticated_media::get_content::v1::Request::PATH_BUILDER.is_supported(&versions);
    let mut url = client.homeserver();
    let prefix = if authenticated {
        vec!["_matrix", "client", "v1", "media", "download"]
    } else {
        vec!["_matrix", "media", "v3", "download"]
    };
    url.path_segments_mut()
        .map_err(|_| CoreError::invalid("Invalid homeserver."))?
        .pop_if_empty()
        .extend(prefix)
        .extend([server.as_str(), id]);
    let roots = super::client_setup::configured_test_certificates(&client.homeserver())?;
    let fetcher = super::media::BoundedMediaFetcher::streaming(&client.homeserver(), roots)?;
    let response = fetcher
        .response(client, url, authenticated)
        .await
        .map_err(transfer_error)?;
    // A declared length over the limit is refused before anything is read
    // or staged; an undeclared or understated length is bounded below.
    if response
        .content_length()
        .is_some_and(|length| length > MAX_SAVE_BYTES)
    {
        return Err(too_large_to_save());
    }
    let (input_tx, input_rx) = mpsc::channel(2);
    let (output_tx, mut output_rx) = mpsc::channel::<io::Result<Vec<u8>>>(2);
    let producer = tokio::spawn(async move {
        let mut stream = response.bytes_stream();
        while let Some(chunk) = stream.next().await {
            match chunk {
                Ok(bytes) => {
                    for chunk in bytes.chunks(CHUNK_BYTES) {
                        if input_tx.send(Ok(chunk.to_vec())).await.is_err() {
                            return;
                        }
                    }
                }
                Err(_) => {
                    let _ = input_tx
                        .send(Err(io::Error::other("Attachment download failed")))
                        .await;
                    return;
                }
            }
        }
    });
    struct Abort(tokio::task::AbortHandle);
    impl Drop for Abort {
        fn drop(&mut self) {
            self.0.abort();
        }
    }
    let _producer = Abort(producer.abort_handle());
    let decoder = tokio::task::spawn_blocking(move || {
        let mut reader = ChannelReader {
            input: input_rx,
            current: io::Cursor::new(Zeroizing::new(Vec::new())),
        };
        let copy = |reader: &mut dyn Read| -> io::Result<()> {
            loop {
                if output_tx.is_closed() {
                    return Ok(());
                }
                let mut bytes = vec![0; CHUNK_BYTES];
                let read = reader.read(&mut bytes)?;
                if read == 0 {
                    return Ok(());
                }
                bytes.truncate(read);
                if output_tx.blocking_send(Ok(bytes)).is_err() {
                    return Ok(());
                }
            }
        };
        let result = if let MediaSource::Encrypted(file) = source.source {
            matrix_sdk_crypto::AttachmentDecryptor::new(&mut reader, file.as_ref().clone().into())
                .map_err(io::Error::other)
                .and_then(|mut decryptor| copy(&mut decryptor))
        } else {
            copy(&mut reader)
        };
        if let Err(error) = result {
            let _ = output_tx.blocking_send(Err(error));
        }
    });
    let mut offset = 0u64;
    while let Some(chunk) = output_rx.recv().await {
        transfer.ensure_open()?;
        let chunk = chunk.map_err(|_| {
            CoreError::new(
                CoreErrorKind::Network,
                "Could not download or verify the complete attachment. No file was saved.",
                true,
            )
        })?;
        let length = chunk.len() as u64;
        if offset.saturating_add(length) > MAX_SAVE_BYTES {
            return Err(too_large_to_save());
        }
        transfer
            .client
            .media()
            .write_chunked_upload(&transfer.request, offset, chunk)
            .await
            .map_err(transfer_error)?;
        offset = offset
            .checked_add(length)
            .ok_or_else(|| CoreError::invalid("Invalid attachment size."))?;
    }
    decoder
        .await
        .map_err(|_| CoreError::invalid("Attachment verification could not finish."))?;
    producer
        .await
        .map_err(|_| CoreError::invalid("Attachment download could not finish."))?;
    Ok(())
}

#[cfg(test)]
#[path = "media_transfer_tests.rs"]
mod tests;
