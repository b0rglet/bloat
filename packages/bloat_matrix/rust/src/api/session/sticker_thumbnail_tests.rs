//! Sticker picker previews against an owned HTTP fixture whose media server
//! thumbnails only one image.
use super::*;
use matrix_sdk::{
    authentication::{SessionTokens, matrix::MatrixSession},
    config::RequestConfig,
    ruma::api::MatrixVersion,
};
use serde_json::{Value, json};
use std::{io::Write, net::TcpListener, sync::Mutex as StdMutex};

const USER: &str = "@fixture:localhost";
const ROOM: &str = "!stickers:localhost";
const PNG: &[u8] = b"\x89PNG fixture";

fn sync_response() -> Value {
    let state = [
        json!({
            "type": "m.room.create", "state_key": "", "sender": USER,
            "event_id": "$create", "origin_server_ts": 1,
            "content": {"creator": USER, "room_version": "10"}
        }),
        json!({
            "type": "m.room.member", "state_key": USER, "sender": USER,
            "event_id": "$join", "origin_server_ts": 2,
            "content": {"membership": "join"}
        }),
        json!({
            "type": "m.room.image_pack", "state_key": "", "sender": USER,
            "event_id": "$pack", "origin_server_ts": 3,
            "content": {"images": {
                "thumbed": {"url": "mxc://localhost/thumbed"},
                "small": {"url": "mxc://localhost/small", "info": {"size": 64}},
                "large": {"url": "mxc://localhost/large", "info": {"size": 50_000_000}},
                "unsized": {"url": "mxc://localhost/unsized"},
                "flaky": {"url": "mxc://localhost/flaky"},
                "flaky-small": {"url": "mxc://localhost/flaky-small", "info": {"size": 64}},
                "busy-small": {"url": "mxc://localhost/busy-small", "info": {"size": 64}},
                "busy-gone-small": {"url": "mxc://localhost/busy-gone-small", "info": {"size": 64}},
                "gone-small": {"url": "mxc://localhost/gone-small", "info": {"size": 64}},
                "understated": {"url": "mxc://localhost/understated", "info": {"size": 64}},
            }}
        }),
    ];
    json!({
        "next_batch": "s1",
        "rooms": {"join": {ROOM: {
            "state": {"events": state},
            "timeline": {"events": [], "limited": false},
            "ephemeral": {"events": []},
            "account_data": {"events": []}
        }}}
    })
}

struct Server {
    origin: String,
    thumbnails: Arc<StdMutex<Vec<String>>>,
    downloads: Arc<StdMutex<Vec<String>>>,
    stop: Arc<AtomicBool>,
    worker: Option<std::thread::JoinHandle<()>>,
}

impl Server {
    fn new() -> Self {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        listener.set_nonblocking(true).unwrap();
        let origin = format!("http://{}", listener.local_addr().unwrap());
        let stop = Arc::new(AtomicBool::new(false));
        let thumbnails = Arc::new(StdMutex::new(Vec::new()));
        let downloads = Arc::new(StdMutex::new(Vec::new()));
        let (stopping, thumbnailed, downloaded) =
            (stop.clone(), thumbnails.clone(), downloads.clone());
        let worker = std::thread::spawn(move || {
            while !stopping.load(Ordering::SeqCst) {
                let (mut socket, _) = match listener.accept() {
                    Ok(value) => value,
                    Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => {
                        std::thread::sleep(Duration::from_millis(2));
                        continue;
                    }
                    Err(error) => panic!("sticker fixture accept failed: {error}"),
                };
                socket.set_nonblocking(false).unwrap();
                // A client that refuses an oversized response stops reading
                // its body; never wait on it forever.
                socket
                    .set_write_timeout(Some(Duration::from_secs(2)))
                    .unwrap();
                let request = super::tests::receive_http_request(&mut socket);
                let text = String::from_utf8_lossy(&request);
                let path = text
                    .lines()
                    .next()
                    .unwrap()
                    .split_whitespace()
                    .nth(1)
                    .unwrap()
                    .split('?')
                    .next()
                    .unwrap()
                    .to_owned();
                let unthumbnailable = (
                    400,
                    "application/json",
                    br#"{"errcode":"M_UNKNOWN","error":"Cannot generate a thumbnail"}"#.to_vec(),
                );
                let unavailable = (
                    503,
                    "application/json",
                    br#"{"errcode":"M_UNKNOWN","error":"Try again later"}"#.to_vec(),
                );
                let missing = (
                    404,
                    "application/json",
                    br#"{"errcode":"M_NOT_FOUND"}"#.to_vec(),
                );
                let (status, kind, body): (u16, &str, Vec<u8>) = if path.ends_with("/sync") {
                    (
                        200,
                        "application/json",
                        sync_response().to_string().into_bytes(),
                    )
                } else if let Some((_, media)) = path.split_once("/media/thumbnail/") {
                    thumbnailed.lock().unwrap().push(media.to_owned());
                    match media {
                        "localhost/thumbed" => (200, "image/png", PNG.to_vec()),
                        "localhost/flaky" => unavailable,
                        "localhost/busy-small" => unavailable,
                        "localhost/busy-gone-small" => unavailable,
                        "localhost/gone-small" => missing,
                        _ => unthumbnailable,
                    }
                } else if let Some((_, media)) = path.split_once("/media/download/") {
                    downloaded.lock().unwrap().push(media.to_owned());
                    match media {
                        "localhost/small" => (200, "image/png", PNG.to_vec()),
                        "localhost/busy-small" => (200, "image/png", PNG.to_vec()),
                        "localhost/flaky-small" => unavailable,
                        "localhost/gone-small" | "localhost/busy-gone-small" => missing,
                        // An undeclared or large original must never be read.
                        _ => (200, "application/octet-stream", vec![0; 2 * 1024 * 1024]),
                    }
                } else if path.ends_with("/keys/upload") {
                    (
                        200,
                        "application/json",
                        br#"{"one_time_key_counts":{"signed_curve25519":50}}"#.to_vec(),
                    )
                } else if path.ends_with("/keys/query") {
                    (
                        200,
                        "application/json",
                        br#"{"device_keys":{},"failures":{}}"#.to_vec(),
                    )
                } else {
                    (
                        404,
                        "application/json",
                        br#"{"errcode":"M_NOT_FOUND"}"#.to_vec(),
                    )
                };
                let _ = write!(
                    socket,
                    "HTTP/1.1 {status} Fixture\r\nContent-Type: {kind}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                    body.len()
                );
                let _ = socket.write_all(&body);
            }
        });
        Self {
            origin,
            thumbnails,
            downloads,
            stop,
            worker: Some(worker),
        }
    }

    async fn session(&self) -> ChatSession {
        // The production media fetcher, which bounds every response.
        let fetcher = crate::api::media::BoundedMediaFetcher::new(
            &url::Url::parse(&self.origin).unwrap(),
            None,
        )
        .unwrap();
        let client = Client::builder()
            .homeserver_url(&self.origin)
            .server_versions([MatrixVersion::V1_15])
            .media_fetcher(fetcher)
            .request_config(
                RequestConfig::new()
                    .retry_limit(0)
                    .timeout(Duration::from_secs(2)),
            )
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
                    user_id: USER.try_into().unwrap(),
                    device_id: "FIXTURE".into(),
                },
                tokens: SessionTokens {
                    access_token: "synthetic-token".into(),
                    refresh_token: None,
                },
            })
            .await
            .unwrap();
        let session = ChatSession::from_client(client).await.unwrap();
        session
            .client
            .sync_once(SyncSettings::default().timeout(Duration::from_millis(1)))
            .await
            .unwrap();
        session
    }
}

impl Drop for Server {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::SeqCst);
        if let Some(worker) = self.worker.take() {
            let result = worker.join();
            if !std::thread::panicking() {
                result.unwrap();
            }
        }
    }
}

async fn preview(session: &ChatSession, name: &str) -> Option<Vec<u8>> {
    session
        .sticker_thumbnail(ROOM.into(), format!("mxc://localhost/{name}"))
        .await
        .unwrap()
}

#[tokio::test]
async fn previews_read_an_original_only_when_its_pack_declares_it_small() {
    let server = Server::new();
    let session = server.session().await;
    assert_eq!(preview(&session, "thumbed").await.as_deref(), Some(PNG));
    // The server cannot thumbnail the rest. Only the original declared within
    // the preview limit is downloaded instead.
    assert_eq!(preview(&session, "small").await.as_deref(), Some(PNG));
    assert_eq!(preview(&session, "large").await, None);
    assert_eq!(preview(&session, "unsized").await, None);
    assert_eq!(preview(&session, "unlisted").await, None);
    // The original is kept in the SDK's media cache, so opening the picker
    // again does not download it again.
    assert_eq!(preview(&session, "small").await.as_deref(), Some(PNG));
    assert_eq!(
        *server.thumbnails.lock().unwrap(),
        [
            "localhost/thumbed",
            "localhost/small",
            "localhost/large",
            "localhost/unsized",
            "localhost/small"
        ]
    );
    assert_eq!(*server.downloads.lock().unwrap(), ["localhost/small"]);
    session.shutdown().await;
}

#[tokio::test]
async fn a_transient_failure_is_reported_and_a_lasting_one_means_no_preview() {
    let server = Server::new();
    let session = server.session().await;
    let failure = |name: &'static str| {
        let session = &session;
        async move {
            session
                .sticker_thumbnail(ROOM.into(), format!("mxc://localhost/{name}"))
                .await
                .unwrap_err()
        }
    };
    // A server error is not "this sticker has no preview": the picker must be
    // able to ask again rather than keep an empty tile.
    for name in ["flaky", "flaky-small"] {
        let error = failure(name).await;
        assert!(matches!(error.kind, CoreErrorKind::Network), "{name}");
        assert!(error.retryable, "{name}");
    }
    // A server that answers a thumbnail it cannot make with a server error
    // still shows an original that its pack declares small.
    assert_eq!(preview(&session, "busy-small").await.as_deref(), Some(PNG));
    // The thumbnail may still work later, so a missing original after a
    // failed thumbnail is reported too.
    let error = failure("busy-gone-small").await;
    assert!(matches!(error.kind, CoreErrorKind::Network));
    assert!(error.retryable);
    // Media the server says it does not have has no preview.
    assert_eq!(preview(&session, "gone-small").await, None);
    // A pack that understates an original's size cannot make the picker read
    // more than the preview limit.
    assert_eq!(preview(&session, "understated").await, None);
    assert_eq!(
        *server.downloads.lock().unwrap(),
        [
            "localhost/flaky-small",
            "localhost/busy-small",
            "localhost/busy-gone-small",
            "localhost/gone-small",
            "localhost/understated"
        ]
    );
    session.shutdown().await;
}
