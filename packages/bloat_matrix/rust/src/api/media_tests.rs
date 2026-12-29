//! Real SDK authentication over an owned loopback HTTP fixture. These tests use
//! the production bounded fetcher rather than substituting its token handling.
use super::*;
use matrix_sdk::{
    authentication::{SessionTokens, matrix::MatrixSession},
    config::RequestConfig,
    ruma::{OwnedMxcUri, UserId, api::MatrixVersion},
};
use std::{
    io::{Read, Write},
    net::{TcpListener, TcpStream},
    sync::atomic::{AtomicBool, AtomicUsize, Ordering},
};

#[derive(Clone, Copy)]
enum Mode {
    Refresh,
    RejectedRefresh,
    UnavailableRefresh,
    RejectedRetry,
    Forbidden,
    LargeError,
}

struct Fixture {
    stop: Arc<AtomicBool>,
    downloads: Arc<AtomicUsize>,
    refreshes: Arc<AtomicUsize>,
    worker: Option<std::thread::JoinHandle<()>>,
}
impl Drop for Fixture {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::SeqCst);
        self.worker.take().unwrap().join().unwrap();
    }
}

fn receive(socket: &mut TcpStream) -> String {
    socket.set_nonblocking(false).unwrap();
    socket
        .set_read_timeout(Some(Duration::from_secs(5)))
        .unwrap();
    let mut bytes = Vec::new();
    loop {
        let mut chunk = [0; 4096];
        let count = socket.read(&mut chunk).unwrap();
        assert_ne!(count, 0, "fixture request ended early");
        bytes.extend_from_slice(&chunk[..count]);
        assert!(bytes.len() <= 16 * 1024);
        if let Some(end) = bytes.windows(4).position(|part| part == b"\r\n\r\n") {
            let headers = String::from_utf8_lossy(&bytes[..end]);
            let length = headers
                .lines()
                .find_map(|line| {
                    line.split_once(':').and_then(|(key, value)| {
                        key.eq_ignore_ascii_case("content-length")
                            .then(|| value.trim().parse::<usize>().unwrap())
                    })
                })
                .unwrap_or(0);
            if bytes.len() >= end + 4 + length {
                return String::from_utf8(bytes).unwrap();
            }
        }
    }
}

async fn fixture(mode: Mode, concurrent: usize, with_refresh: bool) -> (Fixture, Client) {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    listener.set_nonblocking(true).unwrap();
    let origin = format!("http://{}", listener.local_addr().unwrap());
    let stop = Arc::new(AtomicBool::new(false));
    let downloads = Arc::new(AtomicUsize::new(0));
    let refreshes = Arc::new(AtomicUsize::new(0));
    let ready = Arc::new(AtomicUsize::new(0));
    let worker_stop = stop.clone();
    let worker_downloads = downloads.clone();
    let worker_refreshes = refreshes.clone();
    let worker = std::thread::spawn(move || {
        let mut connections = Vec::new();
        while !worker_stop.load(Ordering::SeqCst) {
            let (mut socket, _) = match listener.accept() {
                Ok(value) => value,
                Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => {
                    std::thread::sleep(Duration::from_millis(2));
                    continue;
                }
                Err(error) => panic!("loopback accept failed: {error}"),
            };
            let downloads = worker_downloads.clone();
            let refreshes = worker_refreshes.clone();
            let ready = ready.clone();
            connections.push(std::thread::spawn(move || {
                let request = receive(&mut socket);
                let path = request.lines().next().unwrap().split_whitespace().nth(1).unwrap();
                let (status, body) = if path.ends_with("/refresh") {
                    refreshes.fetch_add(1, Ordering::SeqCst);
                    match mode {
                        Mode::RejectedRefresh => (401, r#"{"errcode":"M_UNKNOWN_TOKEN","error":"fixture refresh rejected"}"#.to_owned()),
                        Mode::UnavailableRefresh => (503, r#"{"errcode":"M_UNKNOWN","error":"fixture unavailable"}"#.to_owned()),
                        _ => (200, r#"{"access_token":"fresh","refresh_token":"fresh-refresh","expires_in_ms":60000}"#.to_owned()),
                    }
                } else if path.contains("/media/download/") {
                    downloads.fetch_add(1, Ordering::SeqCst);
                    let stale = request.lines().any(|line| line.eq_ignore_ascii_case("authorization: Bearer stale"));
                    if stale {
                        // Both downloads have sent the old token before either
                        // receives its 401. This makes refresh coalescing real.
                        ready.fetch_add(1, Ordering::SeqCst);
                        let deadline = std::time::Instant::now() + Duration::from_secs(4);
                        while ready.load(Ordering::SeqCst) < concurrent {
                            assert!(std::time::Instant::now() < deadline, "concurrent media requests did not arrive");
                            std::thread::sleep(Duration::from_millis(1));
                        }
                    }
                    if matches!(mode, Mode::Forbidden) {
                        (401, r#"{"errcode":"M_FORBIDDEN","error":"fixture access denied"}"#.to_owned())
                    } else if matches!(mode, Mode::LargeError) {
                        (401, "x".repeat(8 * 1024 + 1))
                    } else if stale || matches!(mode, Mode::RejectedRetry) {
                        (401, r#"{"errcode":"M_UNKNOWN_TOKEN","error":"fixture access expired"}"#.to_owned())
                    } else {
                        (200, "bounded media payload".to_owned())
                    }
                } else {
                    // SDK restore may query optional account/backup metadata.
                    (404, r#"{"errcode":"M_NOT_FOUND","error":"fixture metadata absent"}"#.to_owned())
                };
                let _ = write!(socket, "HTTP/1.1 {status} Fixture\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len());
            }));
        }
        for connection in connections {
            connection.join().unwrap();
        }
    });
    let fixture = Fixture {
        stop,
        downloads,
        refreshes,
        worker: Some(worker),
    };
    let homeserver = url::Url::parse(&origin).unwrap();
    let client = Client::builder()
        .homeserver_url(homeserver.clone())
        .server_versions([MatrixVersion::V1_11])
        .handle_refresh_tokens()
        .media_fetcher(BoundedMediaFetcher::new(&homeserver, None).unwrap())
        .with_encryption_settings(matrix_sdk::encryption::EncryptionSettings {
            auto_enable_cross_signing: false,
            auto_enable_backups: false,
            ..Default::default()
        })
        .request_config(
            RequestConfig::new()
                .retry_limit(0)
                .timeout(Duration::from_secs(4)),
        )
        .build()
        .await
        .unwrap();
    client
        .restore_session(MatrixSession {
            meta: matrix_sdk::SessionMeta {
                user_id: UserId::parse("@fixture:localhost").unwrap(),
                device_id: "FIXTURE".into(),
            },
            tokens: SessionTokens {
                access_token: "stale".to_owned(),
                refresh_token: with_refresh.then(|| "stale-refresh".to_owned()),
            },
        })
        .await
        .unwrap();
    (fixture, client)
}

async fn download(client: &Client) -> Result<Vec<u8>, Error> {
    client
        .media()
        .get_media_content(
            &MediaRequestParameters {
                source: MediaSource::Plain(OwnedMxcUri::from("mxc://localhost/fixture")),
                format: MediaFormat::File,
            },
            false,
        )
        .await
}

#[tokio::test]
async fn expired_media_token_refreshes_via_sdk_and_retries_once() {
    let (fixture, client) = fixture(Mode::Refresh, 1, true).await;
    let mut changes = client.subscribe_to_session_changes();
    assert_eq!(download(&client).await.unwrap(), b"bounded media payload");
    assert_eq!(fixture.downloads.load(Ordering::SeqCst), 2);
    assert_eq!(fixture.refreshes.load(Ordering::SeqCst), 1);
    assert_eq!(client.access_token().as_deref(), Some("fresh"));
    assert!(matches!(
        changes.try_recv().unwrap(),
        matrix_sdk::SessionChange::TokensRefreshed
    ));
}

/// Inline previews once stayed "loading" until restart: both download slots
/// were held by requests that could wait without limit after their HTTP
/// timeout, such as on a token refresh, so later uncached previews queued
/// forever. A slot must be given back after its deadline.
#[tokio::test]
async fn downloads_waiting_on_a_paused_refresh_give_their_slots_back() {
    let (fixture, client) = fixture(Mode::Refresh, 2, true).await;
    // Bloat pauses rotation like this while it saves the session record.
    let paused = client.lock_session_refresh().await;
    let (first, second) = tokio::time::timeout(MEDIA_SLOT_DEADLINE * 3, async {
        tokio::join!(download(&client), download(&client))
    })
    .await
    .expect("downloads stuck behind a paused refresh never gave up their slots");
    assert!(first.is_err() && second.is_err());
    assert_eq!(fixture.refreshes.load(Ordering::SeqCst), 0);
    drop(paused);
    // The freed slots serve the next preview, which refreshes and succeeds.
    assert_eq!(download(&client).await.unwrap(), b"bounded media payload");
    assert_eq!(fixture.refreshes.load(Ordering::SeqCst), 1);
}

#[tokio::test]
async fn concurrent_expired_media_downloads_share_successful_refresh() {
    let (fixture, client) = fixture(Mode::Refresh, 2, true).await;
    let (a, b) = tokio::join!(download(&client), download(&client));
    assert_eq!(a.unwrap(), b"bounded media payload");
    assert_eq!(b.unwrap(), b"bounded media payload");
    assert_eq!(fixture.downloads.load(Ordering::SeqCst), 4);
    assert_eq!(fixture.refreshes.load(Ordering::SeqCst), 1);
}

#[tokio::test]
async fn media_refresh_failure_is_bounded_and_preserves_auth_classification() {
    for (mode, terminal) in [
        (Mode::RejectedRefresh, true),
        (Mode::UnavailableRefresh, false),
    ] {
        let (fixture, client) = fixture(mode, 1, true).await;
        let error = download(&client).await.unwrap_err();
        assert_eq!(
            super::super::session::session_token_is_invalid(&error),
            terminal
        );
        assert_eq!(fixture.downloads.load(Ordering::SeqCst), 1);
        assert_eq!(fixture.refreshes.load(Ordering::SeqCst), 1);
    }
}

#[tokio::test]
async fn media_auth_rejecting_the_refreshed_token_does_not_loop() {
    let (fixture, client) = fixture(Mode::RejectedRetry, 1, true).await;
    assert!(super::super::session::session_token_is_invalid(
        &download(&client).await.unwrap_err()
    ));
    assert_eq!(fixture.downloads.load(Ordering::SeqCst), 2);
    assert_eq!(fixture.refreshes.load(Ordering::SeqCst), 1);
}

#[tokio::test]
async fn media_without_refresh_token_reports_expiry_without_retry() {
    let (fixture, client) = fixture(Mode::Refresh, 1, false).await;
    assert!(super::super::session::session_token_is_invalid(
        &download(&client).await.unwrap_err()
    ));
    assert_eq!(fixture.downloads.load(Ordering::SeqCst), 1);
    assert_eq!(fixture.refreshes.load(Ordering::SeqCst), 0);
}

#[tokio::test]
async fn unrelated_or_oversized_auth_errors_do_not_trigger_refresh() {
    for mode in [Mode::Forbidden, Mode::LargeError] {
        let (fixture, client) = fixture(mode, 1, true).await;
        assert!(!super::super::session::session_token_is_invalid(
            &download(&client).await.unwrap_err()
        ));
        assert_eq!(fixture.downloads.load(Ordering::SeqCst), 1);
        assert_eq!(fixture.refreshes.load(Ordering::SeqCst), 0);
    }
}

#[tokio::test]
async fn media_transport_keeps_all_redirects_disabled_with_shared_connection_settings() {
    for status in [301, 302, 303, 307, 308] {
        for same_origin in [false, true] {
            let server = TcpListener::bind("127.0.0.1:0").unwrap();
            let other = TcpListener::bind("127.0.0.1:0").unwrap();
            server.set_nonblocking(true).unwrap();
            other.set_nonblocking(true).unwrap();
            let origin =
                url::Url::parse(&format!("http://{}", server.local_addr().unwrap())).unwrap();
            let target = if same_origin {
                origin.join("/redirected-media").unwrap().to_string()
            } else {
                format!("http://{}/redirected-media", other.local_addr().unwrap())
            };
            let accepting = server.try_clone().unwrap();
            let worker = std::thread::spawn(move || {
                let deadline = std::time::Instant::now() + Duration::from_secs(3);
                let mut socket = loop {
                    match accepting.accept() {
                        Ok((socket, _)) => break socket,
                        Err(error)
                            if error.kind() == std::io::ErrorKind::WouldBlock
                                && std::time::Instant::now() < deadline =>
                        {
                            std::thread::sleep(Duration::from_millis(2));
                        }
                        Err(error) => panic!("Expected media transport request: {error}"),
                    }
                };
                let request = receive(&mut socket);
                assert!(request.starts_with("GET /media "));
                assert!(request.lines().any(|line| {
                    line.eq_ignore_ascii_case("authorization: Bearer synthetic-media-token")
                }));
                assert!(
                    request
                        .lines()
                        .any(|line| { line.eq_ignore_ascii_case("user-agent: matrix-rust-sdk") })
                );
                socket
                    .set_write_timeout(Some(Duration::from_secs(3)))
                    .unwrap();
                write!(socket, "HTTP/1.1 {status} Redirect\r\nLocation: {target}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n").unwrap();
            });
            let fetcher = BoundedMediaFetcher::new(&origin, None).unwrap();
            // Exercise the actual media HTTP client: auth allows same-origin
            // redirects, whereas an authenticated media GET must never follow.
            let response = tokio::time::timeout(
                Duration::from_secs(2),
                fetcher
                    .http
                    .get(origin.join("/media").unwrap())
                    .bearer_auth("synthetic-media-token")
                    .send(),
            )
            .await;
            worker.join().unwrap();
            assert_eq!(response.unwrap().unwrap().status().as_u16(), status);
            for listener in [&server, &other] {
                assert!(
                    matches!(listener.accept(), Err(error) if error.kind() == std::io::ErrorKind::WouldBlock),
                    "Media must not connect to a redirect target, even at the same origin"
                );
            }
        }
    }
}

#[tokio::test]
async fn production_media_transport_refuses_plain_http_before_connecting() {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    listener.set_nonblocking(true).unwrap();
    let fetcher =
        BoundedMediaFetcher::new(&url::Url::parse("https://example.test").unwrap(), None).unwrap();
    let response = tokio::time::timeout(
        Duration::from_secs(2),
        fetcher
            .http
            .get(format!("http://{}/media", listener.local_addr().unwrap()))
            .bearer_auth("synthetic-media-token")
            .send(),
    )
    .await;
    assert!(matches!(response, Ok(Err(error)) if error.is_builder()));
    assert!(
        matches!(listener.accept(), Err(error) if error.kind() == std::io::ErrorKind::WouldBlock)
    );
}
