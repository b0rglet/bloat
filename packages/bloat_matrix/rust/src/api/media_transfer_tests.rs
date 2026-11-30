use super::*;
use matrix_sdk::{
    authentication::{SessionTokens, matrix::MatrixSession},
    media::MediaFormat,
    ruma::{OwnedMxcUri, UserId, api::MatrixVersion, events::room::EncryptedFile},
};
use sha2::{Digest, Sha256};
use std::path::Path;
use std::{io::Write, net::TcpListener, sync::Arc, time::Duration};

struct Server {
    origin: String,
    stop: Arc<AtomicBool>,
    worker: Option<std::thread::JoinHandle<()>>,
}
impl Server {
    fn new(body: Vec<u8>) -> Self {
        Self::declaring(None, body)
    }
    /// Serves `body` for every download, declaring `length` as its
    /// Content-Length instead of its real size when given.
    fn declaring(length: Option<u64>, body: Vec<u8>) -> Self {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        listener.set_nonblocking(true).unwrap();
        let origin = format!("http://{}", listener.local_addr().unwrap());
        let stop = Arc::new(AtomicBool::new(false));
        let ending = stop.clone();
        let worker = std::thread::spawn(move || {
            while !ending.load(Ordering::Acquire) {
                let (mut socket, _) = match listener.accept() {
                    Ok(value) => value,
                    Err(error) if error.kind() == io::ErrorKind::WouldBlock => {
                        std::thread::sleep(Duration::from_millis(2));
                        continue;
                    }
                    Err(error) => panic!("{error}"),
                };
                socket.set_nonblocking(false).unwrap();
                socket
                    .set_read_timeout(Some(Duration::from_secs(2)))
                    .unwrap();
                socket
                    .set_write_timeout(Some(Duration::from_secs(2)))
                    .unwrap();
                let mut request = Vec::new();
                while !request.windows(4).any(|part| part == b"\r\n\r\n") {
                    let mut bytes = [0; 1024];
                    let read = socket.read(&mut bytes).unwrap_or(0);
                    if read == 0 {
                        break;
                    }
                    request.extend_from_slice(&bytes[..read]);
                    assert!(request.len() <= 16 * 1024);
                }
                if String::from_utf8_lossy(&request).contains("/media/download/") {
                    if write!(
                        socket,
                        "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                        length.unwrap_or(body.len() as u64)
                    )
                    .is_ok()
                    {
                        for chunk in body.chunks(CHUNK_BYTES) {
                            if socket.write_all(chunk).is_err() {
                                break;
                            }
                        }
                    }
                } else {
                    let body = br#"{"errcode":"M_NOT_FOUND","error":"fixture"}"#;
                    let _ = write!(
                        socket,
                        "HTTP/1.1 404 Missing\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                        body.len()
                    );
                    let _ = socket.write_all(body);
                }
            }
        });
        Self {
            origin,
            stop,
            worker: Some(worker),
        }
    }
    async fn client(&self, path: &Path) -> Client {
        let client = Client::builder()
            .homeserver_url(&self.origin)
            .sqlite_store(path, Some("synthetic-protected-transfer-store"))
            .server_versions([MatrixVersion::V1_15])
            .with_encryption_settings(matrix_sdk::encryption::EncryptionSettings {
                auto_enable_cross_signing: false,
                auto_enable_backups: false,
                ..Default::default()
            })
            .build()
            .await
            .unwrap();
        client
            .restore_session(MatrixSession {
                meta: matrix_sdk::SessionMeta {
                    user_id: UserId::parse("@transfer:localhost").unwrap(),
                    device_id: "TRANSFER".into(),
                },
                tokens: SessionTokens {
                    access_token: "synthetic-transfer-token".into(),
                    refresh_token: None,
                },
            })
            .await
            .unwrap();
        client
    }
}
impl Drop for Server {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::Release);
        self.worker.take().unwrap().join().unwrap();
    }
}

fn encrypted(bytes: &[u8]) -> (Vec<u8>, MediaRequestParameters) {
    let mut source = io::Cursor::new(bytes);
    let mut encryptor = matrix_sdk_crypto::AttachmentEncryptor::new(&mut source);
    let mut ciphertext = Vec::new();
    encryptor.read_to_end(&mut ciphertext).unwrap();
    let info = encryptor.finish();
    let file = EncryptedFile::new(
        OwnedMxcUri::from("mxc://localhost/large"),
        info.encryption_info,
        info.hashes,
    );
    (
        ciphertext,
        MediaRequestParameters {
            source: MediaSource::Encrypted(Box::new(file)),
            format: MediaFormat::File,
        },
    )
}

#[tokio::test]
async fn encrypted_download_above_old_limit_is_verified_and_read_in_bounded_chunks() {
    let bytes = vec![0x6a; 20 * 1024 * 1024 + 13];
    let expected = Sha256::digest(&bytes);
    let (ciphertext, source) = encrypted(&bytes);
    drop(bytes);
    let server = Server::new(ciphertext);
    let directory = tempfile::tempdir().unwrap();
    let client = server.client(directory.path()).await;
    let request = client.media().begin_chunked_media(None).await.unwrap();
    let transfer = AttachmentTransfer::new(
        client.clone(),
        request.clone(),
        CancellationToken::new(),
        0,
        None,
        false,
    );
    download_into(&transfer, source).await.unwrap();
    let size = client
        .media()
        .finish_chunked_upload(&request)
        .await
        .unwrap();
    assert_eq!(size, 20 * 1024 * 1024 + 13);
    transfer.size.store(size, Ordering::Release);
    let mut hash = Sha256::new();
    let mut offset = 0;
    while offset < size {
        let chunk = transfer.read(offset, CHUNK_BYTES as u32).await.unwrap();
        assert!(!chunk.is_empty() && chunk.len() <= CHUNK_BYTES);
        offset += chunk.len() as u64;
        hash.update(chunk);
    }
    assert_eq!(hash.finalize(), expected);
    transfer.cancel().await;
    assert!(
        client
            .media()
            .finish_chunked_upload(&request)
            .await
            .is_err()
    );
}

#[tokio::test]
async fn corrupted_encrypted_download_never_becomes_a_readable_transfer() {
    let (mut ciphertext, source) = encrypted(&vec![0x2a; CHUNK_BYTES * 3]);
    ciphertext[CHUNK_BYTES + 7] ^= 1;
    let server = Server::new(ciphertext);
    let directory = tempfile::tempdir().unwrap();
    let client = server.client(directory.path()).await;
    let request = client.media().begin_chunked_media(None).await.unwrap();
    let transfer = AttachmentTransfer::new(
        client.clone(),
        request.clone(),
        CancellationToken::new(),
        0,
        None,
        false,
    );
    assert!(download_into(&transfer, source).await.is_err());
    assert!(
        client
            .media()
            .chunked_media_size(&request)
            .await
            .unwrap()
            .is_none()
    );
    assert!(transfer.read(0, 1).await.is_err());
    transfer.cancel().await;
    assert!(
        client
            .media()
            .finish_chunked_upload(&request)
            .await
            .is_err()
    );
}

#[tokio::test]
async fn a_download_declaring_more_than_the_limit_is_refused_before_staging() {
    let server = Server::declaring(Some(MAX_SAVE_BYTES + 1), vec![0x2a; 1024]);
    let directory = tempfile::tempdir().unwrap();
    let client = server.client(directory.path()).await;
    let request = client.media().begin_chunked_media(None).await.unwrap();
    let transfer = AttachmentTransfer::new(
        client.clone(),
        request.clone(),
        CancellationToken::new(),
        0,
        None,
        false,
    );
    let source = MediaRequestParameters {
        source: MediaSource::Plain(OwnedMxcUri::from("mxc://localhost/huge")),
        format: MediaFormat::File,
    };
    let error = download_into(&transfer, source).await.unwrap_err();
    assert_eq!(error.message, too_large_to_save().message);
    // Nothing was staged for the refused download.
    assert!(
        client
            .media()
            .chunked_media_size(&request)
            .await
            .unwrap()
            .is_none()
    );
    transfer.cancel().await;
}

#[test]
fn image_upload_metadata_reads_dimensions_without_decoding_pixels() {
    let header = b"GIF89a\x40\x00\x30\x00\x00\x00\x00";
    let info = image_upload_info(90000u32.into(), header);
    assert_eq!(info.width, Some(64u32.into()));
    assert_eq!(info.height, Some(48u32.into()));
    assert_eq!(info.size, Some(90000u32.into()));
    let unknown = image_upload_info(3u32.into(), b"raw");
    assert_eq!(
        (unknown.width, unknown.height, unknown.size),
        (None, None, Some(3u32.into()))
    );
}

#[test]
fn jpeg_dimensions_follow_the_exif_orientation() {
    // A baseline frame header for a 3840x2160 sensor image.
    let mut frame = vec![0xFF, 0xC0, 0x00, 0x11, 0x08];
    frame.extend(2160u16.to_be_bytes());
    frame.extend(3840u16.to_be_bytes());
    frame.extend([3, 1, 0x22, 0, 2, 0x11, 1, 3, 0x11, 1]);
    let exif_typed = |big: bool, tiff_header: &[u8], orientation: u16, kind: u16| {
        let u16b = |value: u16| {
            if big {
                value.to_be_bytes()
            } else {
                value.to_le_bytes()
            }
        };
        let u32b = |value: u32| {
            if big {
                value.to_be_bytes()
            } else {
                value.to_le_bytes()
            }
        };
        let mut tiff = tiff_header.to_vec();
        tiff.extend(u32b(8));
        tiff.extend(u16b(1));
        tiff.extend(u16b(0x0112));
        tiff.extend(u16b(kind));
        tiff.extend(u32b(1));
        tiff.extend(u16b(orientation));
        tiff.extend([0, 0]);
        tiff.extend(u32b(0));
        let mut segment = vec![0xFF, 0xE1];
        segment.extend(((tiff.len() + 8) as u16).to_be_bytes());
        segment.extend(b"Exif\0\0");
        segment.extend(tiff);
        segment
    };
    // The Orientation tag is a SHORT.
    let exif = |big: bool, tiff_header: &[u8], orientation: u16| {
        exif_typed(big, tiff_header, orientation, 3)
    };
    let size = |app1: Vec<u8>| {
        let image = [vec![0xFF, 0xD8], app1, frame.clone()].concat();
        let info = image_upload_info(1000u32.into(), &image);
        (info.width.map(u64::from), info.height.map(u64::from))
    };
    for (big, header) in [(false, &b"II*\0"[..]), (true, &b"MM\0*"[..])] {
        // Orientations 5 to 8 turn the frame a quarter: a portrait photo.
        for orientation in 5..=8 {
            assert_eq!(
                size(exif(big, header, orientation)),
                (Some(2160), Some(3840)),
                "orientation {orientation}"
            );
        }
        for orientation in 1..=4 {
            assert_eq!(
                size(exif(big, header, orientation)),
                (Some(3840), Some(2160)),
                "orientation {orientation}"
            );
        }
    }
    // Without Exif the frame is the displayed size.
    assert_eq!(size(Vec::new()), (Some(3840), Some(2160)));
    // Exif that cannot be read keeps the frame's size: a damaged TIFF header,
    // or an orientation not stored as a SHORT.
    assert_eq!(size(exif(false, b"XX*\0", 6)), (Some(3840), Some(2160)));
    assert_eq!(
        size(exif_typed(false, b"II*\0", 6, 4)),
        (Some(3840), Some(2160))
    );
    // Fill bytes may come before any marker.
    let filled = [
        vec![0xFF, 0xD8, 0xFF, 0xFF],
        exif(false, b"II*\0", 6),
        vec![0xFF],
        frame.clone(),
    ]
    .concat();
    assert!(jpeg_transposed(&filled));
}

#[tokio::test]
async fn staged_image_dimensions_survive_a_split_header() {
    let server = Server::new(Vec::new());
    let root = tempfile::tempdir().unwrap();
    let client = server.client(root.path()).await;
    let image = b"GIF89a\x40\x00\x30\x00\x00\x00\x00";
    let media = client.media();
    let request = media
        .begin_chunked_upload(image.len() as u64)
        .await
        .unwrap();
    for (index, chunk) in image.chunks(3).enumerate() {
        media
            .write_chunked_upload(&request, (index * 3) as u64, chunk.to_vec())
            .await
            .unwrap();
    }
    let size = media.finish_chunked_upload(&request).await.unwrap();
    let transfer =
        AttachmentTransfer::new(client, request, CancellationToken::new(), size, None, false);
    let info = transfer
        .staged_image_info(UInt::new(size).unwrap())
        .await
        .unwrap();
    assert_eq!(
        (info.width, info.height),
        (Some(64u32.into()), Some(48u32.into()))
    );
    transfer.cancel().await;
}
