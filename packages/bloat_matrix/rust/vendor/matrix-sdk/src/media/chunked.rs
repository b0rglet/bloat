// Modified for Bloat from matrix-sdk 0.19.1.
// SPDX-License-Identifier: Apache-2.0
//! Durable, encrypted-at-rest media with bounded network and file buffers.

use std::{
    io::{self, Read},
    time::Duration,
};

use eyeball::SharedObservable;
use matrix_sdk_base::{
    crypto::{AttachmentEncryptor, MediaEncryptionInfo},
    media::store::MediaStoreError,
};
use matrix_sdk_sqlite::SqliteMediaStore;
use mime::Mime;
use ruma::{
    TransactionId, UInt,
    api::{Metadata, client::media, error::ErrorKind},
    events::room::{EncryptedFile, MediaSource},
};
use tokio::sync::{mpsc, oneshot};
use tokio_stream::wrappers::ReceiverStream;

use super::{Media, MediaError, MediaRequestParameters};
use crate::{
    Error, Result, TransmissionProgress, client::futures::retry_after_unknown_token,
    config::RequestConfig, error::RetryKind, http_client::SupportedPathBuilder,
};

const CHUNK_BYTES: usize = 256 * 1024;

fn store_error(error: impl Into<MediaStoreError>) -> Error {
    error.into().into()
}

impl Media {
    fn chunk_store(&self) -> Result<&SqliteMediaStore> {
        self.client.inner.local_media_store.as_ref().ok_or_else(|| {
            io::Error::new(
                io::ErrorKind::Unsupported,
                "Chunked media requires the protected SQLite store",
            )
            .into()
        })
    }

    /// Begin an SDK-owned protected staging object. No plaintext file is made.
    /// Unknown lengths are allowed for downloads; callers must verify received
    /// content before finishing and must cancel abandoned staging objects.
    pub async fn begin_chunked_media(
        &self,
        expected_size: Option<u64>,
    ) -> Result<MediaRequestParameters> {
        let request = Self::make_local_file_media_request(&TransactionId::new());
        self.chunk_store()?
            .begin_chunked(&request, expected_size)
            .await
            .map_err(store_error)?;
        Ok(request)
    }

    /// Apply a known server limit without waiting for network access to stage a file.
    pub async fn begin_chunked_upload(&self, size: u64) -> Result<MediaRequestParameters> {
        let limit = self
            .client
            .inner
            .server_max_upload_size
            .try_lock()
            .ok()
            .and_then(|cached| cached.get().copied());
        Self::check_streamed_upload_size(size, limit)?;
        self.begin_chunked_media(Some(size)).await
    }

    /// Append one contiguous chunk (at most 256 KiB) to a staging object.
    pub async fn write_chunked_upload(
        &self,
        request: &MediaRequestParameters,
        offset: u64,
        data: Vec<u8>,
    ) -> Result<()> {
        self.chunk_store()?
            .write_chunked(request, offset, data)
            .await
            .map_err(store_error)
    }

    /// Seal a complete protected object and return its exact size.
    pub async fn finish_chunked_upload(&self, request: &MediaRequestParameters) -> Result<u64> {
        self.chunk_store()?
            .finish_chunked(request)
            .await
            .map_err(store_error)
    }

    /// Remove an unqueued staging object or a completed temporary download.
    pub async fn cancel_chunked_upload(&self, request: &MediaRequestParameters) -> Result<()> {
        self.chunk_store()?
            .remove_chunked(request)
            .await
            .map_err(store_error)
    }

    /// Read a bounded range of a complete protected object.
    pub async fn read_chunked_media(
        &self,
        request: &MediaRequestParameters,
        offset: u64,
        maximum_bytes: usize,
    ) -> Result<Option<Vec<u8>>> {
        self.chunk_store()?
            .read_chunked(request, offset, maximum_bytes)
            .await
            .map_err(store_error)
    }

    /// Return the size only when the entire object has been sealed successfully.
    pub async fn chunked_media_size(
        &self,
        request: &MediaRequestParameters,
    ) -> Result<Option<u64>> {
        match &self.client.inner.local_media_store {
            Some(store) => store.chunked_size(request).await.map_err(store_error),
            None => Ok(None),
        }
    }

    fn check_streamed_upload_size(size: u64, limit: Option<UInt>) -> Result<()> {
        let size = UInt::new(size).ok_or_else(|| {
            io::Error::new(
                io::ErrorKind::InvalidInput,
                "Media size is not representable",
            )
        })?;
        if let Some(max) = limit.filter(|max| size > *max) {
            return Err(MediaError::MediaTooLargeToUpload { max, current: size }.into());
        }
        Ok(())
    }

    /// Called only by the durable send queue, which owns the source until the
    /// final message has been sent or explicitly cancelled.
    pub(crate) async fn upload_chunked_media(
        &self,
        request: &MediaRequestParameters,
        content_type: &Mime,
        encrypted: bool,
        progress: SharedObservable<TransmissionProgress>,
    ) -> Result<MediaSource> {
        let store = self.chunk_store()?.clone();
        let size = store
            .chunked_size(request)
            .await
            .map_err(store_error)?
            .ok_or(MediaError::LocalMediaNotFound)?;
        let limit = self.client.load_or_fetch_max_upload_size().await?;
        Self::check_streamed_upload_size(size, Some(limit))?;
        let config = RequestConfig::short_retry().timeout(Duration::from_secs(
            (size / super::DEFAULT_UPLOAD_SPEED).max(super::MIN_UPLOAD_REQUEST_TIMEOUT.as_secs()),
        ));
        let mut attempts = 0usize;
        let mut refreshed = false;
        loop {
            attempts += 1;
            type Request = media::create_content::v3::Request;
            let versions =
                <Request as Metadata>::PathBuilder::get_path_builder_input(&self.client, false)
                    .await?;
            let access_token = self.client.access_token();
            let (body, encryption_info) = streamed_body(
                store.clone(),
                request.clone(),
                size,
                encrypted,
                progress.clone(),
            );
            let mut upload = Request::new(Vec::new());
            upload.content_type = Some(
                if encrypted {
                    mime::APPLICATION_OCTET_STREAM.essence_str()
                } else {
                    content_type.essence_str()
                }
                .to_owned(),
            );
            let result = self
                .client
                .inner
                .http_client
                .send_streaming_once(
                    upload,
                    body,
                    size,
                    config,
                    self.client.homeserver().to_string(),
                    access_token.as_deref(),
                    versions,
                )
                .await;
            match result {
                Ok(response) => {
                    let info = encryption_info.await.map_err(|_| {
                        io::Error::new(io::ErrorKind::UnexpectedEof, "Upload source did not finish")
                    })??;
                    return Ok(match info {
                        Some(info) => MediaSource::Encrypted(Box::new(EncryptedFile::new(
                            response.content_uri,
                            info.encryption_info,
                            info.hashes,
                        ))),
                        None => MediaSource::Plain(response.content_uri),
                    });
                }
                Err(error) => {
                    // A reader error reaches reqwest as a failed request body. The
                    // worker retains the local cause; a dropped HTTP body simply
                    // interrupts it and should follow the HTTP retry policy.
                    if let Ok(Err(local)) = encryption_info.await
                        && local.kind() != io::ErrorKind::Interrupted {
                        return Err(local.into());
                    }
                    if matches!(
                        error.client_api_error_kind(),
                        Some(ErrorKind::UnknownToken(_))
                    ) {
                        if let Some(token) = access_token.as_ref() {
                            self.client.auth_ctx().set_access_token_expired(token);
                        }
                        if !refreshed && retry_after_unknown_token(&error, &self.client).await? {
                            refreshed = true;
                            continue;
                        }
                    }
                    if attempts >= config.retry_limit.unwrap_or(1) {
                        return Err(error.into());
                    }
                    let delay = match error.retry_kind() {
                        RetryKind::Transient { retry_after } => retry_after
                            .unwrap_or(Duration::from_millis(500 * (1 << (attempts - 1)))),
                        RetryKind::NetworkFailure => {
                            Duration::from_millis(500 * (1 << (attempts - 1)))
                        }
                        RetryKind::Permanent => return Err(error.into()),
                    };
                    tokio::time::sleep(delay).await;
                }
            }
        }
    }
}

/// A synchronous reader is used only on a blocking worker, allowing the SDK's
/// existing AttachmentEncryptor to remain the sole owner of Matrix file crypto.
struct ChunkReader {
    runtime: tokio::runtime::Handle,
    store: SqliteMediaStore,
    request: MediaRequestParameters,
    offset: u64,
    length: u64,
}
impl Read for ChunkReader {
    fn read(&mut self, buffer: &mut [u8]) -> io::Result<usize> {
        if buffer.is_empty() || self.offset == self.length {
            return Ok(0);
        }
        let bytes = self
            .runtime
            .block_on(self.store.read_chunked(
                &self.request,
                self.offset,
                buffer.len().min(CHUNK_BYTES),
            ))
            .map_err(io::Error::other)?
            .ok_or_else(|| {
                io::Error::new(io::ErrorKind::UnexpectedEof, "Queued media is missing")
            })?;
        if bytes.is_empty()
            || bytes.len() as u64 > self.length - self.offset
            || bytes.len() > buffer.len()
        {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "Queued media is incomplete",
            ));
        }
        buffer[..bytes.len()].copy_from_slice(&bytes);
        self.offset += bytes.len() as u64;
        Ok(bytes.len())
    }
}

type EncryptionResult = oneshot::Receiver<io::Result<Option<MediaEncryptionInfo>>>;

fn send_upload_chunks(
    reader: &mut dyn Read,
    sender: &mpsc::Sender<io::Result<Vec<u8>>>,
    size: u64,
    progress: &SharedObservable<TransmissionProgress>,
) -> io::Result<()> {
    let mut remaining = size;
    while remaining != 0 {
        if sender.is_closed() {
            return Err(io::Error::new(
                io::ErrorKind::Interrupted,
                "Upload cancelled",
            ));
        }
        let mut bytes = vec![0; remaining.min(CHUNK_BYTES as u64) as usize];
        let read = reader.read(&mut bytes)?;
        if read == 0 {
            return Err(io::Error::new(
                io::ErrorKind::UnexpectedEof,
                "Queued media is incomplete",
            ));
        }
        bytes.truncate(read);
        sender
            .blocking_send(Ok(bytes))
            .map_err(|_| io::Error::new(io::ErrorKind::Interrupted, "Upload cancelled"))?;
        progress.update(|p| p.current += read);
        remaining -= read as u64;
    }
    // The HTTP client may drop the receiver as soon as Content-Length bytes
    // arrive. Completion must not require it to poll the stream once more.
    Ok(())
}

fn streamed_body(
    store: SqliteMediaStore,
    request: MediaRequestParameters,
    size: u64,
    encrypted: bool,
    progress: SharedObservable<TransmissionProgress>,
) -> (reqwest::Body, EncryptionResult) {
    let (sender, receiver) = mpsc::channel::<io::Result<Vec<u8>>>(1);
    let (finished, encryption_result) = oneshot::channel();
    let runtime = tokio::runtime::Handle::current();
    progress.update(|p| {
        p.current = 0;
        p.total = size.min(usize::MAX as u64) as usize;
    });
    tokio::task::spawn_blocking(move || {
        let mut reader = ChunkReader {
            runtime,
            store,
            request,
            offset: 0,
            length: size,
        };
        let outcome = if encrypted {
            let mut encryptor = AttachmentEncryptor::new(&mut reader);
            send_upload_chunks(&mut encryptor, &sender, size, &progress)
                .map(|_| Some(encryptor.finish()))
        } else {
            send_upload_chunks(&mut reader, &sender, size, &progress).map(|_| None)
        };
        if let Err(error) = &outcome {
            let _ = sender.blocking_send(Err(io::Error::new(
                error.kind(),
                "Could not read queued media",
            )));
        }
        let _ = finished.send(outcome);
    });
    (
        reqwest::Body::wrap_stream(ReceiverStream::new(receiver)),
        encryption_result,
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::test_utils::{set_client_session, test_client_builder_with_server};
    use matrix_sdk_base::crypto::AttachmentDecryptor;
    use serde_json::json;
    use std::{
        sync::{
            Arc,
            atomic::{AtomicUsize, Ordering},
        },
        time::Duration,
    };
    use wiremock::{
        Mock, ResponseTemplate,
        matchers::{method, path_regex},
    };

    #[test]
    fn consuming_exact_content_length_then_dropping_body_completes_upload() {
        let (sender, mut receiver) = mpsc::channel(1);
        let progress = SharedObservable::<TransmissionProgress>::default();
        // Block the producer after it sends the final chunk. This models a
        // Content-Length HTTP consumer dropping the body before another poll.
        let held = progress.read();
        let producer_progress = progress.clone();
        let producer = std::thread::spawn(move || {
            send_upload_chunks(
                &mut io::Cursor::new(vec![0x5a; 13]),
                &sender,
                13,
                &producer_progress,
            )
        });
        assert_eq!(receiver.blocking_recv().unwrap().unwrap(), vec![0x5a; 13]);
        drop(receiver);
        drop(held);
        producer.join().unwrap().unwrap();
        assert_eq!(progress.get().current, 13);
    }

    #[test]
    fn dropping_body_before_content_length_cancels_upload() {
        let (sender, mut receiver) = mpsc::channel(1);
        let progress = SharedObservable::<TransmissionProgress>::default();
        let held = progress.read();
        let producer_progress = progress.clone();
        let producer = std::thread::spawn(move || {
            send_upload_chunks(
                &mut io::Cursor::new(vec![0x5a; CHUNK_BYTES + 13]),
                &sender,
                (CHUNK_BYTES + 13) as u64,
                &producer_progress,
            )
        });
        assert_eq!(
            receiver.blocking_recv().unwrap().unwrap().len(),
            CHUNK_BYTES
        );
        drop(receiver);
        drop(held);
        assert_eq!(
            producer.join().unwrap().unwrap_err().kind(),
            io::ErrorKind::Interrupted
        );
        assert_eq!(progress.get().current, CHUNK_BYTES);
    }

    #[test]
    fn premature_source_eof_does_not_complete_upload() {
        let (sender, _receiver) = mpsc::channel(1);
        let result = send_upload_chunks(
            &mut io::Cursor::new(vec![0x5a; 13]),
            &sender,
            14,
            &SharedObservable::default(),
        );
        assert_eq!(result.unwrap_err().kind(), io::ErrorKind::UnexpectedEof);
    }

    async fn fixture(max: u64) -> (crate::Client, wiremock::MockServer, tempfile::TempDir) {
        let (builder, server) = test_client_builder_with_server().await;
        let directory = tempfile::tempdir().unwrap();
        let client = builder
            .sqlite_store(directory.path(), Some("streamed-media-test-secret"))
            .build()
            .await
            .unwrap();
        set_client_session(&client).await;
        Mock::given(method("GET"))
            .and(path_regex("/_matrix/.*/config"))
            .respond_with(ResponseTemplate::new(200).set_body_json(json!({"m.upload.size":max})))
            .mount(&server)
            .await;
        (client, server, directory)
    }

    async fn stage(client: &crate::Client, size: usize) -> MediaRequestParameters {
        let media = client.media();
        let request = media.begin_chunked_upload(size as u64).await.unwrap();
        let mut offset = 0;
        while offset < size {
            let len = (size - offset).min(CHUNK_BYTES);
            media
                .write_chunked_upload(&request, offset as u64, vec![0xa5; len])
                .await
                .unwrap();
            offset += len;
        }
        assert_eq!(
            media.finish_chunked_upload(&request).await.unwrap(),
            size as u64
        );
        request
    }

    #[tokio::test]
    async fn streamed_encrypted_upload_exceeds_old_limit_and_decrypts_exactly() {
        let size = 20 * 1024 * 1024 + 7;
        let (client, server, _directory) = fixture((size + 1) as u64).await;
        let request = stage(&client, size).await;
        Mock::given(method("POST"))
            .and(path_regex("/_matrix/media/.*/upload"))
            .respond_with(
                ResponseTemplate::new(200)
                    .set_body_json(json!({"content_uri":"mxc://example.org/large"})),
            )
            .expect(1)
            .mount(&server)
            .await;
        let source = client
            .media()
            .upload_chunked_media(&request, &mime::IMAGE_PNG, true, Default::default())
            .await
            .unwrap();
        let MediaSource::Encrypted(file) = source else {
            panic!("encryption missing")
        };
        let requests = server.received_requests().await.unwrap();
        let upload = requests
            .iter()
            .find(|request| request.method == "POST")
            .unwrap();
        assert_eq!(upload.body.len(), size);
        assert_ne!(&upload.body[..32], &[0xa5; 32]);
        assert_eq!(
            upload.headers.get("content-type").unwrap(),
            "application/octet-stream"
        );
        assert_eq!(
            upload
                .headers
                .get("content-length")
                .unwrap()
                .to_str()
                .unwrap(),
            size.to_string()
        );
        assert!(upload.headers.contains_key("authorization"));
        let mut input = io::Cursor::new(&upload.body);
        let mut decryptor = AttachmentDecryptor::new(&mut input, (*file).into()).unwrap();
        let mut buffer = [0; 8192];
        let mut received = 0;
        loop {
            let read = decryptor.read(&mut buffer).unwrap();
            if read == 0 {
                break;
            }
            assert!(buffer[..read].iter().all(|byte| *byte == 0xa5));
            received += read;
        }
        assert_eq!(received, size);
    }

    #[tokio::test]
    async fn streamed_retry_reopens_complete_source_and_keeps_content_length() {
        let (client, server, _directory) = fixture(4 * 1024 * 1024).await;
        let request = stage(&client, 2 * 1024 * 1024 + 3).await;
        let attempts = Arc::new(AtomicUsize::new(0));
        let count = attempts.clone();
        Mock::given(method("POST"))
            .and(path_regex("/_matrix/media/.*/upload"))
            .respond_with(move |request: &wiremock::Request| {
                assert_eq!(request.body.len(), 2 * 1024 * 1024 + 3);
                assert!(request.body.iter().all(|byte| *byte == 0xa5));
                if count.fetch_add(1, Ordering::SeqCst) == 0 {
                    ResponseTemplate::new(503)
                        .set_body_json(json!({"errcode":"M_UNKNOWN","error":"temporary"}))
                } else {
                    ResponseTemplate::new(200)
                        .set_body_json(json!({"content_uri":"mxc://example.org/retried"}))
                }
            })
            .expect(2)
            .mount(&server)
            .await;
        let source = client
            .media()
            .upload_chunked_media(
                &request,
                &mime::APPLICATION_OCTET_STREAM,
                false,
                Default::default(),
            )
            .await
            .unwrap();
        assert!(matches!(source, MediaSource::Plain(_)));
        assert_eq!(attempts.load(Ordering::SeqCst), 2);
    }

    #[tokio::test]
    async fn dropping_stream_stops_producer_without_consuming_file() {
        let (client, _server, _directory) = fixture(4 * 1024 * 1024).await;
        let request = stage(&client, 3 * 1024 * 1024).await;
        let progress = SharedObservable::<TransmissionProgress>::default();
        let (body, finished) = streamed_body(
            client.inner.local_media_store.as_ref().unwrap().clone(),
            request,
            3 * 1024 * 1024,
            true,
            progress,
        );
        drop(body);
        let result = tokio::time::timeout(Duration::from_secs(3), finished)
            .await
            .unwrap()
            .unwrap();
        assert_eq!(result.unwrap_err().kind(), io::ErrorKind::Interrupted);
    }

    #[tokio::test]
    async fn server_limit_is_preserved_for_streamed_uploads() {
        let (client, server, _directory) = fixture(1000).await;
        let request = stage(&client, 1001).await;
        assert!(
            !server
                .received_requests()
                .await
                .unwrap()
                .iter()
                .any(|req| { req.url.path().ends_with("/config") })
        );
        assert!(matches!(
            client
                .media()
                .upload_chunked_media(
                    &request,
                    &mime::APPLICATION_OCTET_STREAM,
                    false,
                    Default::default(),
                )
                .await,
            Err(Error::Media(MediaError::MediaTooLargeToUpload { .. }))
        ));
        assert!(matches!(
            client.media().begin_chunked_upload(1001).await,
            Err(Error::Media(MediaError::MediaTooLargeToUpload { .. }))
        ));
        assert!(
            !server
                .received_requests()
                .await
                .unwrap()
                .iter()
                .any(|req| { req.url.path().ends_with("/upload") })
        );
    }
}
