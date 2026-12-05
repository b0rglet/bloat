use super::super::client_setup::{
    authentication_http_client, local_test_certificates, normalize_homeserver, permits_redirect,
};
use super::*;
use matrix_sdk::config::RequestConfig;
use matrix_sdk_ui::timeline::TimelineItem;
use url::Url;

pub(super) fn map_window<'a>(
    items: impl DoubleEndedIterator<Item = &'a TimelineItem>,
) -> Vec<TimelineMessage> {
    map_window_for_user(items, None)
}

#[test]
fn authentication_redirects_require_the_original_secure_origin() {
    let secure = Url::parse("https://example.test/login").unwrap();
    assert!(permits_redirect(
        &secure,
        &secure.join("/canonical/login").unwrap()
    ));
    for target in [
        "http://example.test/login",
        "https://other.test/login",
        "https://example.test:8443/login",
        "http://127.0.0.1/login",
    ] {
        assert!(!permits_redirect(&secure, &Url::parse(target).unwrap()));
    }
    let local = Url::parse("http://127.0.0.1:18008/login").unwrap();
    assert!(permits_redirect(
        &local,
        &local.join("/canonical/login").unwrap()
    ));
    assert!(!permits_redirect(
        &local,
        &Url::parse("http://127.0.0.1:18009/login").unwrap()
    ));
}

pub(super) fn receive_http_request(stream: &mut std::net::TcpStream) -> Vec<u8> {
    use std::io::Read;
    stream
        .set_read_timeout(Some(Duration::from_secs(3)))
        .unwrap();
    let mut request = Vec::new();
    let mut buffer = [0; 1024];
    loop {
        let size = stream.read(&mut buffer).unwrap();
        assert!(size > 0, "request ended before its body");
        request.extend_from_slice(&buffer[..size]);
        if let Some(headers_end) = request.windows(4).position(|part| part == b"\r\n\r\n") {
            let headers = std::str::from_utf8(&request[..headers_end]).unwrap();
            let length: usize = headers
                .lines()
                .find_map(|line| {
                    line.to_ascii_lowercase()
                        .strip_prefix("content-length:")
                        .map(|value| value.trim().parse().unwrap())
                })
                .unwrap_or(0);
            if request.len() >= headers_end + 4 + length {
                return request;
            }
        }
        assert!(request.len() < 1024 * 1024);
    }
}

async fn rejected_token_fixture(
    operation: &'static str,
    refresh_response: Option<(u16, &str)>,
) -> (Client, std::thread::JoinHandle<()>) {
    use std::io::Write;
    use std::net::TcpListener;

    let server = TcpListener::bind("127.0.0.1:0").unwrap();
    server.set_nonblocking(true).unwrap();
    let origin = format!("http://{}", server.local_addr().unwrap());
    let refresh_response = refresh_response.map(|(status, body)| (status, body.to_owned()));
    let worker = std::thread::spawn(move || {
        for path in [operation, "refresh"] {
            let deadline = std::time::Instant::now() + Duration::from_secs(5);
            let mut initialization_requests = 0;
            loop {
                let mut socket = loop {
                    match server.accept() {
                        Ok((socket, _)) => break socket,
                        Err(error)
                            if error.kind() == std::io::ErrorKind::WouldBlock
                                && std::time::Instant::now() < deadline =>
                        {
                            std::thread::sleep(Duration::from_millis(5));
                        }
                        Err(error) => panic!("Expected {path} request: {error}"),
                    }
                };
                socket.set_nonblocking(false).unwrap();
                let request = receive_http_request(&mut socket);
                let request_text = String::from_utf8_lossy(&request);
                let mut request_line = request_text.lines().next().unwrap().split_whitespace();
                let method = request_line.next().unwrap();
                let target = request_line.next().unwrap().split('?').next().unwrap();
                let expected_method = if path == "sync" { "GET" } else { "POST" };
                let expected =
                    method == expected_method && target == format!("/_matrix/client/v3/{path}");
                // Restoring the real SDK also checks secret-storage/backup
                // account data. An absent optional key must not consume the
                // logout/refresh responses or trigger a token refresh.
                if !expected && method == "GET" {
                    initialization_requests += 1;
                    assert!(initialization_requests <= 16);
                    let body = r#"{"errcode":"M_NOT_FOUND","error":"no fixture account data"}"#;
                    write!(socket, "HTTP/1.1 404 Not Found\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len()).unwrap();
                    continue;
                }
                // sync_once flushes initial SDK E2EE requests before its
                // sync request. Complete those requests without consuming
                // the deliberately rejected access/refresh pair.
                if !expected
                    && method == "POST"
                    && matches!(
                        target,
                        "/_matrix/client/v3/keys/upload" | "/_matrix/client/v3/keys/query"
                    )
                {
                    initialization_requests += 1;
                    assert!(initialization_requests <= 16);
                    let body = if target.ends_with("/upload") {
                        r#"{"one_time_key_counts":{"signed_curve25519":50}}"#
                    } else {
                        r#"{"device_keys":{},"failures":{}}"#
                    };
                    write!(socket, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len()).unwrap();
                    continue;
                }
                assert!(
                    expected,
                    "Unexpected fixture request: {}",
                    String::from_utf8_lossy(&request).lines().next().unwrap()
                );
                if path == "refresh" {
                    assert!(request.ends_with(br#"{"refresh_token":"synthetic-refresh"}"#));
                }
                let response = if path == operation {
                    Some((
                        401,
                        r#"{"errcode":"M_UNKNOWN_TOKEN","error":"revoked access token"}"#,
                    ))
                } else {
                    refresh_response
                        .as_ref()
                        .map(|(status, body)| (*status, body.as_str()))
                };
                if let Some((status, body)) = response {
                    write!(socket, "HTTP/1.1 {status} Fixture\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len()).unwrap();
                }
                break;
            }
        }
    });
    let client = Client::builder()
        .homeserver_url(origin)
        .server_versions([matrix_sdk::ruma::api::MatrixVersion::V1_11])
        .handle_refresh_tokens()
        .with_encryption_settings(matrix_sdk::encryption::EncryptionSettings {
            auto_enable_cross_signing: false,
            auto_enable_backups: false,
            ..Default::default()
        })
        .request_config(
            RequestConfig::new()
                .retry_limit(0)
                .timeout(Duration::from_secs(2)),
        )
        .build()
        .await
        .unwrap();
    client
        .restore_session(matrix_sdk::authentication::matrix::MatrixSession {
            meta: matrix_sdk::SessionMeta {
                user_id: matrix_sdk::ruma::UserId::parse("@fixture:localhost").unwrap(),
                device_id: "FIXTURE".into(),
            },
            tokens: matrix_sdk::authentication::SessionTokens {
                access_token: "synthetic-access".to_owned(),
                refresh_token: Some("synthetic-refresh".to_owned()),
            },
        })
        .await
        .unwrap();
    (client, worker)
}

#[tokio::test]
async fn logout_accepts_definite_revocation_after_automatic_refresh() {
    let (client, worker) = rejected_token_fixture(
        "logout",
        Some((
            401,
            r#"{"errcode":"M_UNKNOWN_TOKEN","error":"revoked refresh token"}"#,
        )),
    )
    .await;
    let session = ChatSession::from_client(client).await.unwrap();
    session.logout().await.unwrap();
    assert!(session.stop.is_cancelled());
    worker.join().unwrap();
}

#[tokio::test]
async fn room_actions_classify_nested_and_cached_refresh_rejections() {
    for (response, invalid) in [
        (
            Some((
                401,
                r#"{"errcode":"M_UNKNOWN_TOKEN","error":"revoked refresh token"}"#,
            )),
            true,
        ),
        (
            Some((
                403,
                r#"{"errcode":"M_FORBIDDEN","error":"request refused"}"#,
            )),
            false,
        ),
        (
            Some((
                503,
                r#"{"errcode":"M_UNKNOWN","error":"temporarily unavailable"}"#,
            )),
            false,
        ),
        (Some((401, "malformed response")), false),
        (None, false),
    ] {
        let (client, worker) = rejected_token_fixture("logout", response).await;
        let error = client.logout().await.unwrap_err();
        assert!(error.client_api_error_kind().is_none());
        assert_eq!(session_token_is_invalid(&error), invalid);
        let matrix_sdk::Error::Http(http) = error else {
            panic!("Expected SDK HTTP error")
        };
        let cached =
            matrix_sdk::Error::Http(Box::new(matrix_sdk::HttpError::Cached(Arc::new(*http))));
        assert_eq!(session_token_is_invalid(&cached), invalid);
        let mapped = super::super::rooms::action_error("join this room", &cached);
        assert_eq!(
            mapped.kind,
            if invalid {
                CoreErrorKind::SessionExpired
            } else {
                CoreErrorKind::Network
            }
        );
        assert_eq!(mapped.retryable, !invalid);
        worker.join().unwrap();
    }
}

#[tokio::test]
async fn logout_keeps_sessions_after_unproven_refresh_failures() {
    for response in [
        Some((
            403,
            r#"{"errcode":"M_FORBIDDEN","error":"request refused"}"#,
        )),
        Some((
            503,
            r#"{"errcode":"M_UNKNOWN","error":"temporarily unavailable"}"#,
        )),
        Some((401, "malformed response")),
        None,
    ] {
        let (client, worker) = rejected_token_fixture("logout", response).await;
        let session = ChatSession::from_client(client).await.unwrap();
        let error = session.logout().await.unwrap_err();
        assert_eq!(error.kind, CoreErrorKind::Network);
        assert!(error.retryable);
        assert!(!session.stop.is_cancelled());
        session.shutdown().await;
        worker.join().unwrap();
    }
}

#[tokio::test]
async fn sync_rooms_rejects_duplicates_and_releases_completed_or_dropped_owners() {
    let directory = tempfile::tempdir().unwrap();
    let client = build_client(
        "http://127.0.0.1:1",
        directory.path().to_str().unwrap(),
        "disposable-local-store-key-32-characters",
        false,
    )
    .await
    .unwrap();
    let session = ChatSession::from_client(client).await.unwrap();

    for cancel in [false, true] {
        let (started, observed) = tokio::sync::oneshot::channel();
        let mut started = Some(started);
        let (release, released) = tokio::sync::oneshot::channel();
        let mut released = Some(released);
        let mut sync = Box::pin(session.sync_rooms(|update| {
            assert_eq!(update.status, SyncStatus::Connecting);
            started.take().unwrap().send(()).unwrap();
            let released = released.take().unwrap();
            async move { released.await.unwrap() }
        }));
        tokio::select! {
            result = observed => result.unwrap(),
            result = &mut sync => panic!("Sync ended before publishing: {result:?}"),
            _ = tokio::time::sleep(Duration::from_secs(3)) => panic!("Sync did not publish"),
        }

        // Rejected subscriptions must leave the existing owner intact.
        for _ in 0..2 {
            let error = session
                .sync_rooms(|_| std::future::ready(false))
                .await
                .unwrap_err();
            assert_eq!(error.kind, CoreErrorKind::InvalidInput);
            assert!(!error.retryable);
        }
        if cancel {
            drop(sync);
        } else {
            release.send(false).unwrap();
            sync.await.unwrap();
        }

        // Both a closed stream and a cancelled subscription permit a new
        // real sync owner without shutting down the shared session.
        let mut published = false;
        session
            .sync_rooms(|_| {
                published = true;
                std::future::ready(false)
            })
            .await
            .unwrap();
        assert!(published);
    }
    session.shutdown().await;
}

#[tokio::test]
async fn sync_rooms_classifies_refresh_rejections_as_terminal_only_when_invalid() {
    for (response, invalid) in [
        (
            Some((
                401,
                r#"{"errcode":"M_UNKNOWN_TOKEN","error":"revoked refresh token"}"#,
            )),
            true,
        ),
        (
            Some((
                403,
                r#"{"errcode":"M_FORBIDDEN","error":"request refused"}"#,
            )),
            false,
        ),
        (
            Some((
                503,
                r#"{"errcode":"M_UNKNOWN","error":"temporarily unavailable"}"#,
            )),
            false,
        ),
        (Some((401, "malformed response")), false),
        (None, false),
    ] {
        let (client, worker) = rejected_token_fixture("sync", response).await;
        let session = ChatSession::from_client(client).await.unwrap();
        let mut statuses = Vec::new();
        tokio::time::timeout(
            Duration::from_secs(3),
            session.sync_rooms(|update| {
                let keep_open = update.status != SyncStatus::Reconnecting;
                statuses.push(update.status);
                std::future::ready(keep_open)
            }),
        )
        .await
        .unwrap()
        .unwrap();
        assert_eq!(statuses.first(), Some(&SyncStatus::Connecting));
        assert_eq!(
            statuses.last(),
            Some(&if invalid {
                SyncStatus::SessionExpired
            } else {
                SyncStatus::Reconnecting
            })
        );
        assert!(!session.sync_running.load(Ordering::SeqCst));
        assert!(!session.stop.is_cancelled());
        session.shutdown().await;
        worker.join().unwrap();
    }
}

#[test]
fn session_errors_classify_only_definite_oauth_refresh_invalid_grants() {
    use matrix_sdk::authentication::oauth::error::{
        BasicErrorResponse, BasicErrorResponseType, HttpClientError, OAuthError, RequestTokenError,
    };

    let server_error = |kind| {
        OAuthError::RefreshToken(RequestTokenError::ServerResponse(BasicErrorResponse::new(
            kind, None, None,
        )))
    };
    for (oauth, invalid) in [
        (server_error(BasicErrorResponseType::InvalidGrant), true),
        (server_error(BasicErrorResponseType::InvalidClient), false),
        (server_error(BasicErrorResponseType::InvalidRequest), false),
        (
            OAuthError::RefreshToken(RequestTokenError::Request(HttpClientError::Io(
                std::io::Error::new(std::io::ErrorKind::ConnectionRefused, "synthetic refusal"),
            ))),
            false,
        ),
        (
            OAuthError::RefreshToken(RequestTokenError::Other("malformed response".to_owned())),
            false,
        ),
        (OAuthError::NotAuthenticated, false),
    ] {
        let error = matrix_sdk::Error::Http(Box::new(matrix_sdk::HttpError::Cached(Arc::new(
            matrix_sdk::HttpError::RefreshToken(matrix_sdk::RefreshTokenError::OAuth(Arc::new(
                oauth,
            ))),
        ))));
        assert_eq!(session_token_is_invalid(&error), invalid);
        let mapped = super::super::rooms::action_error("join this room", &error);
        assert_eq!(
            mapped.kind,
            if invalid {
                CoreErrorKind::SessionExpired
            } else {
                CoreErrorKind::Network
            }
        );
        assert_eq!(mapped.retryable, !invalid);
    }
    let direct_oauth =
        matrix_sdk::Error::OAuth(Box::new(server_error(BasicErrorResponseType::InvalidGrant)));
    assert!(!session_token_is_invalid(&direct_oauth));
}

#[tokio::test]
async fn authentication_transport_blocks_cross_origin_replay_but_keeps_same_origin_posts() {
    use std::io::Write;
    use std::net::TcpListener;
    const BODY: &str = "password=disposable-test-value";
    for status in [307, 308] {
        for same_origin in [false, true] {
            let server = TcpListener::bind("127.0.0.1:0").unwrap();
            let other = TcpListener::bind("127.0.0.1:0").unwrap();
            other.set_nonblocking(true).unwrap();
            let origin = format!("http://{}", server.local_addr().unwrap());
            let target = if same_origin {
                origin.clone()
            } else {
                format!("http://{}", other.local_addr().unwrap())
            };
            let worker = std::thread::spawn(move || {
                let (mut socket, _) = server.accept().unwrap();
                let first = receive_http_request(&mut socket);
                assert!(first.ends_with(BODY.as_bytes()));
                write!(socket, "HTTP/1.1 {status} Redirect\r\nLocation: {target}/canonical/login\r\nContent-Length: 0\r\nConnection: close\r\n\r\n").unwrap();
                drop(socket);
                if same_origin {
                    let (mut socket, _) = server.accept().unwrap();
                    let second = receive_http_request(&mut socket);
                    assert!(second.starts_with(b"POST /canonical/login "));
                    assert!(second.ends_with(BODY.as_bytes()));
                    socket
                        .write_all(
                            b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}",
                        )
                        .unwrap();
                }
            });
            let url = Url::parse(&format!("{origin}/login")).unwrap();
            let client = authentication_http_client(&url, None).unwrap();
            let result = client.post(url).body(BODY).send().await;
            if same_origin {
                assert_eq!(result.unwrap().status(), reqwest::StatusCode::OK);
            } else {
                assert!(result.unwrap_err().is_redirect());
                assert!(
                    matches!(other.accept(), Err(error) if error.kind() == std::io::ErrorKind::WouldBlock)
                );
            }
            worker.join().unwrap();
        }
    }
}

#[tokio::test]
async fn production_authentication_transport_refuses_plain_http_before_connecting() {
    let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    listener.set_nonblocking(true).unwrap();
    let client =
        authentication_http_client(&Url::parse("https://example.test").unwrap(), None).unwrap();
    assert!(
        client
            .post(format!("http://{}/login", listener.local_addr().unwrap()))
            .body("synthetic")
            .send()
            .await
            .is_err()
    );
    assert!(
        matches!(listener.accept(), Err(error) if error.kind() == std::io::ErrorKind::WouldBlock)
    );
}

#[test]
fn missing_or_partial_restore_store_is_rejected_without_creating_files() {
    let directory = tempfile::tempdir().unwrap();
    let missing = directory.path().join("missing");
    assert!(validate_restore_store(&missing).is_err());
    assert!(!missing.exists());
    assert!(validate_restore_store(directory.path()).is_err());
    for name in ["matrix-sdk-state.sqlite3", "matrix-sdk-crypto.sqlite3"] {
        std::fs::write(directory.path().join(name), b"partial").unwrap();
    }
    assert!(validate_restore_store(directory.path()).is_err());
}

#[tokio::test]
async fn restore_rejects_empty_crypto_account_without_creating_keys() {
    use matrix_sdk_crypto::store::CryptoStore;
    let directory = tempfile::tempdir().unwrap();
    let secret = "disposable-test-store-secret-32-characters";
    // A normal, encrypted SDK store with valid SQLite headers but no login
    // account is indistinguishable from a schema-only incomplete backup.
    let client = build_client(
        "http://127.0.0.1:1",
        directory.path().to_str().unwrap(),
        secret,
        false,
    )
    .await
    .unwrap();
    drop(client);
    validate_restore_store(directory.path()).unwrap();
    let error = ChatSession::restore(
        "http://127.0.0.1:1".into(),
        r#"{"user_id":"@restore:test","device_id":"EXISTING","access_token":"disposable"}"#.into(),
        directory.path().to_str().unwrap().into(),
        secret.into(),
    )
    .await
    .err()
    .expect("restore must not initialize a missing account");
    assert_eq!(error.kind, CoreErrorKind::Storage);
    let store = matrix_sdk::SqliteCryptoStore::open(directory.path(), Some(secret))
        .await
        .unwrap();
    assert!(store.load_account().await.unwrap().is_none());
    store.close().await.unwrap();
}

#[tokio::test]
async fn restore_validates_encrypted_account_identity_and_preserves_keys() {
    use matrix_sdk_crypto::{
        Account,
        store::{CryptoStore, types::PendingChanges},
    };
    let directory = tempfile::tempdir().unwrap();
    let secret = "disposable-test-store-secret-32-characters";
    let user = matrix_sdk::ruma::user_id!("@restore:test");
    let device = matrix_sdk::ruma::device_id!("EXISTING");
    let account = Account::with_device_id(user, device);
    let keys = account.identity_keys();
    let store = matrix_sdk::SqliteCryptoStore::open(directory.path(), Some(secret))
        .await
        .unwrap();
    store
        .save_pending_changes(PendingChanges {
            account: Some(account),
        })
        .await
        .unwrap();
    store.close().await.unwrap();
    let expected = matrix_sdk::SessionMeta {
        user_id: user.to_owned(),
        device_id: device.to_owned(),
    };
    validate_restore_account(directory.path(), secret, &expected)
        .await
        .unwrap();
    for mismatch in [
        matrix_sdk::SessionMeta {
            user_id: matrix_sdk::ruma::user_id!("@other:test").to_owned(),
            ..expected.clone()
        },
        matrix_sdk::SessionMeta {
            device_id: matrix_sdk::ruma::device_id!("OTHER").to_owned(),
            ..expected.clone()
        },
    ] {
        assert_eq!(
            validate_restore_account(directory.path(), secret, &mismatch)
                .await
                .unwrap_err()
                .kind,
            CoreErrorKind::Storage
        );
    }
    assert_eq!(
        validate_restore_account(directory.path(), "incorrect-store-secret", &expected)
            .await
            .unwrap_err()
            .kind,
        CoreErrorKind::Storage
    );
    let store = matrix_sdk::SqliteCryptoStore::open(directory.path(), Some(secret))
        .await
        .unwrap();
    assert_eq!(
        store.load_account().await.unwrap().unwrap().identity_keys(),
        keys
    );
    store.close().await.unwrap();
}

#[tokio::test]
async fn shutdown_orders_queue_enablement_and_late_resumption() {
    let directory = tempfile::tempdir().unwrap();
    let client = build_client(
        "http://127.0.0.1:1",
        directory.path().to_str().unwrap(),
        "disposable-local-store-key-32-characters",
        false,
    )
    .await
    .unwrap();
    let session = Arc::new(ChatSession::from_client(client).await.unwrap());
    let gate = session.queue_lifecycle.lock().await;
    let owner = session.clone();
    let closing = tokio::spawn(async move { owner.shutdown().await });
    tokio::task::yield_now().await;
    let owner = session.clone();
    let resuming = tokio::spawn(async move { owner.resume_queue().await });
    drop(gate);
    closing.await.unwrap();
    assert!(!resuming.await.unwrap());
    assert!(!session.client.send_queue().is_enabled());
    assert!(!session.resume_queue().await);
}

#[test]
fn local_test_ca_never_changes_remote_server_trust() {
    let url = Url::parse("https://example.test").unwrap();
    let error = local_test_certificates(&url, Some(Path::new("unused-ca.pem"))).unwrap_err();
    assert_eq!(error.kind, CoreErrorKind::InvalidInput);
}

#[test]
fn invalid_local_test_ca_fails_closed() {
    let root = tempfile::tempdir().unwrap();
    let file = root.path().join("ca.pem");
    let url = Url::parse("http://127.0.0.1:1").unwrap();
    for contents in [None, Some(&b""[..]), Some(&b"not a certificate"[..])] {
        if let Some(bytes) = contents {
            std::fs::write(&file, bytes).unwrap();
        }
        let error = local_test_certificates(&url, Some(&file)).unwrap_err();
        assert_eq!(error.kind, CoreErrorKind::Storage);
    }
}

#[tokio::test]
async fn native_session_can_be_released_outside_the_async_runtime() {
    let directory = tempfile::tempdir().unwrap();
    let client = build_client(
        "http://127.0.0.1:1",
        directory.path().to_str().unwrap(),
        "disposable-local-store-key-32-characters",
        false,
    )
    .await
    .unwrap();
    let session = ChatSession::from_client(client).await.unwrap();
    std::thread::spawn(move || drop(session))
        .join()
        .expect("Dart-thread session cleanup must not panic");
    tokio::task::yield_now().await;
}

#[tokio::test]
async fn side_view_shares_sdk_ownership_and_has_independent_cancellation() {
    let directory = tempfile::tempdir().unwrap();
    let client = build_client(
        "http://127.0.0.1:1",
        directory.path().to_str().unwrap(),
        "disposable-local-store-key-32-characters",
        false,
    )
    .await
    .unwrap();
    let parent = ChatSession::from_client(client).await.unwrap();
    let view = parent.timeline_view().unwrap();
    assert!(Arc::ptr_eq(&parent.room_locks, &view.room_locks));
    assert!(Arc::ptr_eq(&parent.read_updates, &view.read_updates));
    assert!(Arc::ptr_eq(&parent.action_revision, &view.action_revision));
    assert!(Arc::ptr_eq(
        &parent.room_notifications,
        &view.room_notifications
    ));
    assert!(Arc::ptr_eq(
        &parent.verification_inbox,
        &view.verification_inbox
    ));
    assert!(parent.timeline_view().is_err());
    assert!(view.timeline_view().is_err());
    for op in [
        4, 11, 12, 14, 18, 24, 25, 76, 82, 86, 93, 97, 190, 191, 195, 196, 197, 199, 200, 202, 205,
    ] {
        assert!(!view.allows_operation(op), "side view accepted {op}");
    }
    // Thread panes read reaction details and reply thumbnails on their view.
    for op in [
        5, 6, 7, 10, 26, 37, 43, 70, 71, 81, 172, 180, 184, 194, 216, 219, 220, 221,
    ] {
        assert!(view.allows_operation(op));
    }
    view.shutdown().await;
    assert!(view.ensure_open().is_err());
    assert!(parent.ensure_open().is_ok());
    let next = parent.timeline_view().unwrap();
    drop(view); // Cannot release the replacement's slot a second time.
    assert!(parent.timeline_view().is_err());
    parent.shutdown().await;
    assert!(next.ensure_open().is_err());
    assert!(parent.timeline_view().is_err());
}

#[tokio::test]
async fn person_verification_requires_local_trust_before_any_network_request() {
    let directory = tempfile::tempdir().unwrap();
    let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    listener.set_nonblocking(true).unwrap();
    let client = build_client(
        &format!("http://{}", listener.local_addr().unwrap()),
        directory.path().to_str().unwrap(),
        "disposable-local-store-key-32-characters",
        false,
    )
    .await
    .unwrap();
    let session = ChatSession::from_client(client).await.unwrap();
    let error = match session
        .request_user_verification("@peer:example.org".to_owned())
        .await
    {
        Err(error) => error,
        Ok(_) => panic!("a session without trusted cross-signing secrets must fail"),
    };
    assert_eq!(error.kind, CoreErrorKind::Authentication);
    assert!(!error.retryable);
    assert!(error.message.contains("recover your account keys"));
    assert_eq!(
        listener.accept().unwrap_err().kind(),
        std::io::ErrorKind::WouldBlock
    );
    session.shutdown().await;
}

#[test]
fn homeserver_validation_never_sends_credentials_over_remote_http() {
    for invalid in [
        "http://example.org",
        "ftp://example.org",
        "https://user:secret@example.org",
        "https://example.org?token=secret",
        "",
    ] {
        assert!(normalize_homeserver(invalid).is_err(), "accepted {invalid}");
    }
    assert_eq!(
        normalize_homeserver(" matrix.org ").unwrap().as_str(),
        "https://matrix.org/"
    );
    assert!(normalize_homeserver("http://127.0.0.1:18008").is_ok());
}

#[tokio::test]
#[ignore = "requires the disposable loopback homeserver: tool/test_matrix.sh"]
async fn local_encrypted_roundtrip_and_restore() {
    use matrix_sdk::ruma::{
        api::client::room::{create_room, get_room_event},
        serde::Raw,
    };

    let server = std::env::var("BLOAT_TEST_SERVER").expect("local test server URL");
    assert_eq!(Url::parse(&server).unwrap().host_str(), Some("127.0.0.1"));
    let mut credentials = String::new();
    std::io::stdin()
        .read_line(&mut credentials)
        .expect("private fixture pipe");
    let credentials: serde_json::Value =
        serde_json::from_str(&credentials).expect("fixture credentials");
    let password = credentials["password"]
        .as_str()
        .expect("disposable password")
        .to_owned();
    let alice_name = "probe_alice".to_owned();
    let bob_name = "probe_bob".to_owned();
    let alice_dir = tempfile::tempdir().unwrap();
    let bob_dir = tempfile::tempdir().unwrap();
    let secret = "bloat-local-test-key-not-a-real-account-secret".to_owned();
    let data_path = alice_dir.path().to_str().unwrap().to_owned();
    let alice = ChatSession::login(
        server.clone(),
        alice_name,
        password.clone(),
        data_path.clone(),
        secret.clone(),
    )
    .await
    .unwrap();
    let bob = ChatSession::login(
        server.clone(),
        bob_name,
        password.clone(),
        bob_dir.path().to_str().unwrap().to_owned(),
        secret.clone(),
    )
    .await
    .unwrap();
    let settings = || SyncSettings::default().timeout(Duration::from_millis(50));
    alice.client.sync_once(settings()).await.unwrap();
    bob.client.sync_once(settings()).await.unwrap();

    // Establish disposable trusted clients, then verify a fresh Bloat device.
    for client in [&alice.client, &bob.client] {
        if let Err(error) = client.encryption().bootstrap_cross_signing(None).await {
            use matrix_sdk::ruma::api::client::uiaa;
            let response = error.as_uiaa_response().expect("password UIAA challenge");
            let mut auth = uiaa::Password::new(
                uiaa::UserIdentifier::Matrix(uiaa::MatrixUserIdentifier::new(
                    client.user_id().unwrap().to_string(),
                )),
                password.clone(),
            );
            auth.session = response.session.clone();
            client
                .encryption()
                .bootstrap_cross_signing(Some(uiaa::AuthData::Password(auth)))
                .await
                .unwrap();
        }
    }

    let new_device_dir = tempfile::tempdir().unwrap();
    let new_device = ChatSession::login(
        server.clone(),
        "probe_alice".to_owned(),
        password.clone(),
        new_device_dir.path().to_str().unwrap().to_owned(),
        secret.clone(),
    )
    .await
    .unwrap();
    new_device.client.sync_once(settings()).await.unwrap();
    assert!(!new_device.security_status().await.unwrap().verified);
    // The trusted client must learn the newly uploaded device keys before
    // receiving its request (as an already-running client does on sync).
    alice
        .client
        .encryption()
        .request_user_identity(alice.client.user_id().unwrap())
        .await
        .unwrap();
    let verification = new_device.request_device_verification().await.unwrap();
    let flow_id = verification.request.flow_id().to_owned();
    let own_id = alice.client.user_id().unwrap();
    let (mut started, mut accepted, mut trusted_accepted, mut confirmed) =
        (false, false, false, false);
    let mut verified = false;
    for _ in 0..80 {
        alice.client.sync_once(settings()).await.unwrap();
        new_device.client.sync_once(settings()).await.unwrap();
        if !trusted_accepted
            && let Some(request) = alice
                .client
                .encryption()
                .get_verification_request(own_id, &flow_id)
                .await
        {
            request.accept().await.unwrap();
            trusted_accepted = true;
        }
        let update = verification
            .update(&mut started, &mut accepted)
            .await
            .unwrap();
        if let Some(sas) = alice
            .client
            .encryption()
            .get_verification(own_id, &flow_id)
            .await
            .and_then(|value| value.sas())
        {
            sas.accept().await.unwrap();
            if update.stage == "compare" && sas.can_be_presented() && !confirmed {
                let (a, b, c) = sas.decimals().unwrap();
                assert_eq!(update.decimals, [a, b, c]);
                assert_eq!(update.emoji.len(), 7);
                verification.confirm().await.unwrap();
                sas.confirm().await.unwrap();
                confirmed = true;
            }
        }
        if update.stage == "done" {
            verified = true;
            break;
        }
        tokio::time::sleep(Duration::from_millis(75)).await;
    }
    assert!(verified, "the two devices complete real SAS verification");
    for _ in 0..20 {
        alice.client.sync_once(settings()).await.unwrap();
        new_device.client.sync_once(settings()).await.unwrap();
        new_device
            .client
            .encryption()
            .request_user_identity(own_id)
            .await
            .unwrap();
        if new_device.security_status().await.unwrap().verified {
            break;
        }
        tokio::time::sleep(Duration::from_millis(75)).await;
    }
    assert!(new_device.security_status().await.unwrap().verified);
    new_device.shutdown().await;

    // Enable secret storage without replacing any prior identity/backup.
    for _ in 0..20 {
        alice.client.sync_once(settings()).await.unwrap();
        if alice.security_status().await.unwrap().recovery == "disabled" {
            break;
        }
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    let recovery_key = alice.enable_key_recovery().await.unwrap();
    assert!(
        alice.enable_key_recovery().await.is_err(),
        "existing recovery is never replaced"
    );
    let mut request = create_room::v3::Request::new();
    request.name = Some("Bloat local encrypted probe".to_owned());
    request.invite = vec![bob.client.user_id().unwrap().to_owned()];
    request.initial_state = vec![
        Raw::from_json_string(
            serde_json::json!({
                "type": "m.room.encryption", "state_key": "",
                "content": { "algorithm": "m.megolm.v1.aes-sha2" }
            })
            .to_string(),
        )
        .unwrap(),
    ];
    let room = alice.client.create_room(request).await.unwrap();
    let room_id = room.room_id().to_owned();
    bob.client.sync_once(settings()).await.unwrap();
    bob.client.join_room_by_id(&room_id).await.unwrap();
    alice.client.sync_once(settings()).await.unwrap();
    bob.client.sync_once(settings()).await.unwrap();
    assert!(
        alice
            .room(room_id.as_str())
            .unwrap()
            .encryption_state()
            .is_encrypted()
    );
    let alice_timeline = alice
        .room(room_id.as_str())
        .unwrap()
        .timeline()
        .await
        .unwrap();
    let bob_timeline = Arc::new(
        bob.room(room_id.as_str())
            .unwrap()
            .timeline()
            .await
            .unwrap(),
    );

    let mut alerts = bob.notifications.subscribe();
    bob.notifications_ready.store(true, Ordering::SeqCst);

    // Pause the SDK queue so local-echo identity can be observed reliably.
    alice.client.send_queue().set_enabled(false).await;
    alice
        .send_text(room_id.to_string(), "Encrypted hello from Bloat".to_owned())
        .await
        .unwrap();
    let pending = wait_for_message(&alice_timeline, "Encrypted hello from Bloat").await;
    assert_eq!(pending.status, MessageStatus::Pending);
    alice
        .retry_message(room_id.to_string(), pending.transaction_id.clone().unwrap())
        .await
        .unwrap();
    alice.client.send_queue().set_enabled(true).await;
    let mut received = None;
    for _ in 0..40 {
        alice.client.sync_once(settings()).await.unwrap();
        bob.client.sync_once(settings()).await.unwrap();
        let items = bob_timeline.items().await;
        received = map_window(items.iter().map(Arc::as_ref))
            .into_iter()
            .find(|message| message.body == "Encrypted hello from Bloat");
        if received.is_some() {
            break;
        }
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    let received = received.expect("recipient decrypts the queued message");
    let alert = tokio::time::timeout(Duration::from_secs(5), alerts.recv())
        .await
        .unwrap()
        .unwrap();
    assert_eq!(alert.room_id, room_id.as_str());
    assert_ne!(alert.sender_id, bob.client.user_id().unwrap().as_str());
    let first_read = alert.event_id.clone();
    let baseline = super::super::read_state::initial_anchor(&bob.room(room_id.as_str()).unwrap())
        .await
        .unwrap()
        .unwrap();
    bob.advance_read_state(room_id.to_string(), first_read.clone(), None, false)
        .await
        .unwrap();
    for _ in 0..3 {
        bob.client.sync_once(settings()).await.unwrap();
    }
    assert_eq!(
        bob.room(room_id.as_str())
            .unwrap()
            .fully_read_event_id()
            .unwrap()
            .as_str(),
        baseline
    );
    let seed_items = bob_timeline.items().await;
    let seed_messages = map_window(seed_items.iter().map(Arc::as_ref));
    let (_, start_known) = super::super::read_state::read_context(
        seed_items.iter().map(Arc::as_ref),
        &seed_messages,
        Some(baseline.clone()),
    );
    assert!(
        start_known,
        "hidden SDK markers resolve the start of readable messages"
    );
    bob.advance_read_state(
        room_id.to_string(),
        first_read.clone(),
        Some(first_read.clone()),
        false,
    )
    .await
    .unwrap();
    // A private read clears Bob's state without exposing it to Alice.
    for _ in 0..3 {
        bob.client.sync_once(settings()).await.unwrap();
        alice.client.sync_once(settings()).await.unwrap();
    }
    use matrix_sdk::ruma::events::receipt::{ReceiptThread, ReceiptType};
    let bob_room = bob.room(room_id.as_str()).unwrap();
    let alice_room = alice.room(room_id.as_str()).unwrap();
    assert_eq!(
        bob_room
            .load_user_receipt(
                ReceiptType::ReadPrivate,
                &ReceiptThread::Main,
                bob.client.user_id().unwrap()
            )
            .await
            .unwrap()
            .unwrap()
            .0
            .as_str(),
        first_read
    );
    assert!(
        alice_room
            .load_user_receipt(
                ReceiptType::Read,
                &ReceiptThread::Main,
                bob.client.user_id().unwrap()
            )
            .await
            .unwrap()
            .is_none()
    );
    // Enabling public sharing publishes the same position even though its
    // private receipt already exists. Other clients update without reopening.
    bob.advance_read_state(room_id.to_string(), first_read.clone(), None, true)
        .await
        .unwrap();
    for _ in 0..3 {
        bob.client.sync_once(settings()).await.unwrap();
        alice.client.sync_once(settings()).await.unwrap();
    }
    assert_eq!(
        alice_room
            .load_user_receipt(
                ReceiptType::Read,
                &ReceiptThread::Main,
                bob.client.user_id().unwrap()
            )
            .await
            .unwrap()
            .unwrap()
            .0
            .as_str(),
        first_read
    );
    let read_message = wait_for_message(&alice_timeline, "Encrypted hello from Bloat").await;
    assert!(
        read_message
            .read_by
            .iter()
            .any(|reader| reader.user_id == bob.client.user_id().unwrap().as_str())
    );
    // Seen receipts may move beyond a gap, but fully-read must remain at
    // the contiguous frontier until the intervening content is read.
    alice
        .send_text(room_id.to_string(), "Gap read probe".to_owned())
        .await
        .unwrap();
    for _ in 0..3 {
        alice.client.sync_once(settings()).await.unwrap();
        bob.client.sync_once(settings()).await.unwrap();
    }
    alice
        .send_text(room_id.to_string(), "Latest read probe".to_owned())
        .await
        .unwrap();
    for _ in 0..3 {
        alice.client.sync_once(settings()).await.unwrap();
        bob.client.sync_once(settings()).await.unwrap();
    }
    let latest = wait_for_message(&bob_timeline, "Latest read probe")
        .await
        .event_id
        .unwrap();
    bob.advance_read_state(
        room_id.to_string(),
        latest.clone(),
        Some(first_read.clone()),
        true,
    )
    .await
    .unwrap();
    for _ in 0..3 {
        bob.client.sync_once(settings()).await.unwrap();
        alice.client.sync_once(settings()).await.unwrap();
    }
    assert_eq!(bob_room.fully_read_event_id().unwrap().as_str(), first_read);
    let bounded_items = bob_timeline.items().await;
    let tail = map_window(bounded_items.iter().map(Arc::as_ref))
        .into_iter()
        .filter(|message| message.event_id.as_deref() == Some(latest.as_str()))
        .collect::<Vec<_>>();
    let (_, start_known) = super::super::read_state::read_context(
        bounded_items.iter().map(Arc::as_ref),
        &tail,
        Some(first_read.clone()),
    );
    assert!(
        !start_known,
        "a cropped window must not erase an intervening unread gap"
    );
    assert_eq!(
        bob_room
            .load_user_receipt(
                ReceiptType::ReadPrivate,
                &ReceiptThread::Main,
                bob.client.user_id().unwrap()
            )
            .await
            .unwrap()
            .unwrap()
            .0
            .as_str(),
        latest
    );
    // Delayed/retried older work cannot rewind an existing receipt.
    bob.advance_read_state(
        room_id.to_string(),
        first_read.clone(),
        Some(first_read),
        true,
    )
    .await
    .unwrap();
    bob.client.sync_once(settings()).await.unwrap();
    assert_eq!(
        bob_room
            .load_user_receipt(
                ReceiptType::ReadPrivate,
                &ReceiptThread::Main,
                bob.client.user_id().unwrap()
            )
            .await
            .unwrap()
            .unwrap()
            .0
            .as_str(),
        latest
    );
    bob.advance_read_state(
        room_id.to_string(),
        latest.clone(),
        Some(latest.clone()),
        true,
    )
    .await
    .unwrap();
    for _ in 0..3 {
        bob.client.sync_once(settings()).await.unwrap();
        alice.client.sync_once(settings()).await.unwrap();
    }
    assert_eq!(bob_room.fully_read_event_id().unwrap().as_str(), latest);
    let on_alice = wait_for_message(&alice_timeline, "Latest read probe").await;
    assert!(
        on_alice
            .read_by
            .iter()
            .any(|reader| reader.user_id == bob.client.user_id().unwrap().as_str())
    );
    // The latest-event service is lazy. Registering a summary must produce
    // an event fence so delayed unread snapshots cannot hide new arrivals.
    let mut fenced = false;
    for _ in 0..100 {
        let summary = crate::api::rooms::summary(&bob_room, None).await;
        if summary.latest_event_id.as_deref() == Some(latest.as_str()) {
            fenced = true;
            break;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    assert!(fenced, "SDK room summaries expose their latest event");
    // Read positions and fully-read state synchronize to a second device.
    let other_bob_dir = tempfile::tempdir().unwrap();
    let other_bob = ChatSession::login(
        server.clone(),
        "probe_bob".to_owned(),
        password.clone(),
        other_bob_dir.path().to_str().unwrap().to_owned(),
        secret.clone(),
    )
    .await
    .unwrap();
    other_bob.client.sync_once(settings()).await.unwrap();
    let other_room = other_bob.room(room_id.as_str()).unwrap();
    assert_eq!(other_room.fully_read_event_id().unwrap().as_str(), latest);
    assert_eq!(
        other_room
            .load_user_receipt(
                ReceiptType::ReadPrivate,
                &ReceiptThread::Main,
                other_bob.client.user_id().unwrap()
            )
            .await
            .unwrap()
            .unwrap()
            .0
            .as_str(),
        latest
    );
    other_bob.shutdown().await;

    // Mark-unread is an independent reminder, including an immediate clear
    // before the previous flag has echoed through sync.
    bob.set_room_unread(room_id.to_string(), true)
        .await
        .unwrap();
    bob.set_room_unread(room_id.to_string(), false)
        .await
        .unwrap();
    bob.client.sync_once(settings()).await.unwrap();
    assert!(!bob_room.is_marked_unread());
    assert_eq!(received.kind, MessageKind::Text);
    alice.client.sync_once(settings()).await.unwrap();
    let accepted = wait_for_message(&alice_timeline, "Encrypted hello from Bloat").await;
    assert_eq!(
        pending.id, accepted.id,
        "server acknowledgement preserves local row identity"
    );

    // Query raw server data to prove the server stored ciphertext.
    let event_id = matrix_sdk::ruma::EventId::parse(received.event_id.unwrap()).unwrap();
    let raw = bob
        .client
        .send(get_room_event::v3::Request::new(room_id.clone(), event_id))
        .await
        .unwrap();
    let raw_json: serde_json::Value = serde_json::from_str(raw.event.json().get()).unwrap();
    assert_eq!(raw_json["type"], "m.room.encrypted");
    assert!(
        !raw.event
            .json()
            .get()
            .contains("Encrypted hello from Bloat")
    );

    tokio::time::timeout(Duration::from_secs(30), async {
        alice
            .client
            .encryption()
            .backups()
            .wait_for_steady_state()
            .await
    })
    .await
    .unwrap()
    .unwrap();
    let recovered_dir = tempfile::tempdir().unwrap();
    let recovered = ChatSession::login(
        server.clone(),
        "probe_alice".to_owned(),
        password.clone(),
        recovered_dir.path().to_str().unwrap().to_owned(),
        secret.clone(),
    )
    .await
    .unwrap();
    recovered.client.sync_once(settings()).await.unwrap();
    let recovered_timeline = Arc::new(
        recovered
            .room(room_id.as_str())
            .unwrap()
            .timeline()
            .await
            .unwrap(),
    );
    *recovered.active_timeline.lock().await = Some(ActiveTimeline {
        thread_root: None,
        subscription_id: 1,
        timeline: recovered_timeline.clone(),
        cancel: CancellationToken::new(),
    });
    recovered.recover_keys(recovery_key).await.unwrap();
    recovered
        .client
        .encryption()
        .backups()
        .download_room_keys_for_room(&room_id)
        .await
        .unwrap();
    recovered_timeline.paginate_backwards(20).await.unwrap();
    let historical = wait_for_message(&recovered_timeline, "Encrypted hello from Bloat").await;
    assert_eq!(historical.kind, MessageKind::Text);
    assert!(recovered.security_status().await.unwrap().verified);
    recovered.shutdown().await;

    // A persisted queue must resume without opening its room first.
    alice.client.send_queue().set_enabled(false).await;
    alice
        .send_text(room_id.to_string(), "Queued before restoring".to_owned())
        .await
        .unwrap();
    let record = alice.session_record().await.unwrap();
    let device_id = record.device_id.clone();
    alice.shutdown().await;
    drop(alice_timeline);
    drop(room);
    drop(alice);

    let restored = ChatSession::restore(server, record.session_json, data_path, secret)
        .await
        .unwrap();
    assert_eq!(
        restored.session_record().await.unwrap().device_id,
        device_id
    );
    restored
        .client
        .send_queue()
        .respawn_tasks_for_rooms_with_unsent_requests()
        .await;
    let mut restored_send_seen = false;
    for _ in 0..40 {
        restored.client.sync_once(settings()).await.unwrap();
        bob.client.sync_once(settings()).await.unwrap();
        let items = bob_timeline.items().await;
        let matching = map_window(items.iter().map(Arc::as_ref))
            .into_iter()
            .filter(|message| message.body == "Queued before restoring")
            .count();
        assert!(
            matching <= 1,
            "restored queue must not create duplicate sends"
        );
        if matching == 1 {
            restored_send_seen = true;
            break;
        }
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    assert!(
        restored_send_seen,
        "persisted send resumes after restoration"
    );
    let restored_timeline = Arc::new(
        restored
            .room(room_id.as_str())
            .unwrap()
            .timeline()
            .await
            .unwrap(),
    );
    restored_timeline.paginate_backwards(50).await.unwrap();
    let history = wait_for_message(&restored_timeline, "Encrypted hello from Bloat").await;
    assert_eq!(
        history.kind,
        MessageKind::Text,
        "persisted keys decrypt existing history"
    );
    while alerts.try_recv().is_ok() {}
    bob.client
        .notification_settings()
        .await
        .set_room_notification_mode(
            &room_id,
            matrix_sdk::notification_settings::RoomNotificationMode::Mute,
        )
        .await
        .unwrap();
    bob.client.sync_once(settings()).await.unwrap();
    restored
        .send_text(room_id.to_string(), "Muted encrypted probe".to_owned())
        .await
        .unwrap();
    let mut muted_received = false;
    for _ in 0..30 {
        restored.client.sync_once(settings()).await.unwrap();
        bob.client.sync_once(settings()).await.unwrap();
        if map_window(bob_timeline.items().await.iter().map(Arc::as_ref))
            .iter()
            .any(|message| message.body == "Muted encrypted probe")
        {
            muted_received = true;
            break;
        }
        tokio::time::sleep(Duration::from_millis(75)).await;
    }
    assert!(muted_received);
    assert!(
        alerts.try_recv().is_err(),
        "muted rooms must not produce desktop notification events"
    );
    super::action_tests::exercise_actions(
        &restored,
        &bob,
        restored_timeline.clone(),
        bob_timeline.clone(),
    )
    .await;
    restored.shutdown().await;
    bob.shutdown().await;
}

async fn wait_for_message(timeline: &Timeline, body: &str) -> TimelineMessage {
    for _ in 0..50 {
        let items = timeline.items().await;
        if let Some(message) = map_window(items.iter().map(Arc::as_ref))
            .into_iter()
            .find(|message| message.body == body)
        {
            return message;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    panic!("expected probe message was not present in the timeline");
}

#[test]
fn moderators_can_remove_every_sent_message_kind_of_others() {
    let kinds = [
        MessageKind::Text,
        MessageKind::Poll,
        MessageKind::Sticker,
        MessageKind::MissingKeys,
        MessageKind::Unsupported,
        MessageKind::Redacted,
        MessageKind::Sticker,
    ];
    let mut messages = crate::api::benchmark::timeline(kinds.len() as u32, 0, 1).messages;
    for (message, kind) in messages.iter_mut().zip(kinds) {
        message.kind = kind;
        message.is_own = false;
        message.can_redact = false;
    }
    // A row without an event ID has nothing to redact yet.
    messages[6].event_id = None;
    allow_moderator_removal(&mut messages);
    let allowed: Vec<_> = messages.iter().map(|m| m.can_redact).collect();
    assert_eq!(allowed, [true, true, true, false, false, false, false]);
}
