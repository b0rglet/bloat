//! Password sign-in failures through the real SDK and an owned loopback server.
use super::super::errors::password_login_error;
use super::*;
use matrix_sdk::config::RequestConfig;
use std::{
    io::{Read, Write},
    net::{TcpListener, TcpStream},
    sync::atomic::AtomicUsize,
};

const USERNAME: &str = "fixture-login-user";
const PASSWORD: &str = "fixture-login-password";
const STORE_SECRET: &str = "fixture-login-store-secret-at-least-32-bytes";
const ACCESS_TOKEN: &str = "fixture-login-access-token";

#[derive(Clone, Copy)]
enum LoginResponse {
    Http(u16, &'static str),
    Disconnect,
    DiscoveryDisconnect,
    FallbackHttp(u16, &'static str),
    FallbackDisconnect,
    Stall,
    ChangeDevice,
}

struct LoginServer {
    origin: String,
    login_calls: Arc<AtomicUsize>,
    well_known_calls: Arc<AtomicUsize>,
    fallback_calls: Arc<AtomicUsize>,
    stop: Arc<AtomicBool>,
    worker: Option<std::thread::JoinHandle<()>>,
}

impl LoginServer {
    fn new(login_response: LoginResponse) -> Self {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        listener.set_nonblocking(true).unwrap();
        let origin = format!("http://{}", listener.local_addr().unwrap());
        let stop = Arc::new(AtomicBool::new(false));
        let stopping = stop.clone();
        let login_calls = Arc::new(AtomicUsize::new(0));
        let received = login_calls.clone();
        let well_known_calls = Arc::new(AtomicUsize::new(0));
        let received_well_known = well_known_calls.clone();
        let fallback_calls = Arc::new(AtomicUsize::new(0));
        let received_fallback = fallback_calls.clone();
        let worker = std::thread::spawn(move || {
            while !stopping.load(Ordering::SeqCst) {
                let (mut socket, _) = match listener.accept() {
                    Ok(connection) => connection,
                    Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => {
                        std::thread::sleep(Duration::from_millis(2));
                        continue;
                    }
                    Err(error) => panic!("Could not accept a login fixture request: {error}"),
                };
                // Darwin can inherit the listener's nonblocking mode.
                socket.set_nonblocking(false).unwrap();
                socket
                    .set_read_timeout(Some(Duration::from_secs(2)))
                    .unwrap();
                socket
                    .set_write_timeout(Some(Duration::from_secs(2)))
                    .unwrap();
                let Some((method, path)) = request_route(&mut socket) else {
                    continue;
                };
                if path == "/.well-known/matrix/client" {
                    received_well_known.fetch_add(1, Ordering::SeqCst);
                }
                let response = if matches!(login_response, LoginResponse::DiscoveryDisconnect) {
                    None
                } else if path == "/_matrix/client/versions" {
                    received_fallback.fetch_add(1, Ordering::SeqCst);
                    match login_response {
                        LoginResponse::FallbackHttp(status, body) => {
                            Some((status, body.to_owned()))
                        }
                        LoginResponse::FallbackDisconnect => None,
                        _ => Some((200, r#"{"versions":["v1.15"]}"#.to_owned())),
                    }
                } else if method == "POST" && path.ends_with("/login") {
                    let call = received.fetch_add(1, Ordering::SeqCst);
                    match login_response {
                        LoginResponse::Http(status, body) => Some((status, body.to_owned())),
                        LoginResponse::Disconnect
                        | LoginResponse::DiscoveryDisconnect
                        | LoginResponse::FallbackHttp(..)
                        | LoginResponse::FallbackDisconnect => None,
                        LoginResponse::Stall => {
                            // The timeout test uses a short reqwest deadline; allow
                            // fixture teardown to wake this bounded stall promptly.
                            for _ in 0..100 {
                                if stopping.load(Ordering::SeqCst) {
                                    break;
                                }
                                std::thread::sleep(Duration::from_millis(10));
                            }
                            None
                        }
                        LoginResponse::ChangeDevice => Some((
                            200,
                            serde_json::json!({
                                "user_id": "@fixture-login-user:localhost",
                                "device_id": if call == 0 { "FIXTURE_A" } else { "FIXTURE_B" },
                                "access_token": ACCESS_TOKEN,
                            })
                            .to_string(),
                        )),
                    }
                } else {
                    // Missing well-known falls back to /versions. Background
                    // encryption requests also receive a permanent response.
                    Some((404, r#"{"errcode":"M_NOT_FOUND"}"#.to_owned()))
                };
                if let Some((status, body)) = response {
                    let _ = write!(
                        socket,
                        "HTTP/1.1 {status} Fixture\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                        body.len()
                    );
                }
            }
        });
        Self {
            origin,
            login_calls,
            well_known_calls,
            fallback_calls,
            stop,
            worker: Some(worker),
        }
    }

    async fn login(&self, path: &Path) -> Result<ChatSession, CoreError> {
        self.login_with_store_secret(path, STORE_SECRET).await
    }

    async fn login_with_store_secret(
        &self,
        path: &Path,
        store_secret: &str,
    ) -> Result<ChatSession, CoreError> {
        tokio::time::timeout(
            Duration::from_secs(25),
            ChatSession::login(
                self.origin.clone(),
                USERNAME.to_owned(),
                PASSWORD.to_owned(),
                path.to_str().unwrap().to_owned(),
                store_secret.to_owned(),
            ),
        )
        .await
        .expect("password login did not finish within the fixture deadline")
    }
}

impl Drop for LoginServer {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::SeqCst);
        if let Some(worker) = self.worker.take() {
            let result = worker.join();
            if !std::thread::panicking() {
                result.expect("login fixture worker failed");
            }
        }
    }
}

fn request_route(socket: &mut TcpStream) -> Option<(String, String)> {
    let mut request = Vec::new();
    let mut chunk = [0; 1024];
    while request.len() < 64 * 1024 {
        let count = socket.read(&mut chunk).ok()?;
        if count == 0 {
            return None;
        }
        request.extend_from_slice(&chunk[..count]);
        let Some(end) = request.windows(4).position(|part| part == b"\r\n\r\n") else {
            continue;
        };
        let headers = std::str::from_utf8(&request[..end]).ok()?;
        let length = headers
            .lines()
            .find_map(|line| {
                let (name, value) = line.split_once(':')?;
                name.eq_ignore_ascii_case("content-length")
                    .then(|| value.trim().parse::<usize>().ok())
                    .flatten()
            })
            .unwrap_or(0);
        if request.len() < end + 4 + length {
            continue;
        }
        let mut route = headers.lines().next()?.split_whitespace();
        let method = route.next()?.to_owned();
        let path = route.next()?.split('?').next()?.to_owned();
        // Read the complete body before replying, but retain no credentials.
        return Some((method, path));
    }
    None
}

fn assert_safe_message(error: &CoreError, server: &LoginServer) {
    for forbidden in [
        USERNAME,
        PASSWORD,
        STORE_SECRET,
        ACCESS_TOKEN,
        "fixture-login-detail",
        &server.origin,
    ] {
        assert!(
            !error.message.contains(forbidden),
            "login error exposed fixture input"
        );
    }
}

async fn assert_login_failure(response: LoginResponse, kind: CoreErrorKind, retryable: bool) {
    let server = LoginServer::new(response);
    let store = tempfile::tempdir().unwrap();
    let error = match server.login(store.path()).await {
        Err(error) => error,
        Ok(session) => {
            session.shutdown().await;
            panic!("Failed password login unexpectedly produced a session");
        }
    };
    assert!(server.login_calls.load(Ordering::SeqCst) > 0);
    assert_eq!(error.kind, kind);
    assert_eq!(error.retryable, retryable);
    assert_safe_message(&error, &server);
    if let LoginResponse::Http(_, body) = response {
        assert!(
            !error.message.contains(body),
            "login error exposed a response body"
        );
    }
}

async fn sdk_login_error(server: &LoginServer, timeout: Duration) -> matrix_sdk::HttpError {
    use matrix_sdk::ruma::api::{
        MatrixVersion,
        client::{
            session::login::v3::{LoginInfo, Password, Request},
            uiaa::{MatrixUserIdentifier, UserIdentifier},
        },
    };

    let client = Client::builder()
        .homeserver_url(&server.origin)
        .server_versions([MatrixVersion::V1_15])
        .build()
        .await
        .unwrap();
    let identifier = UserIdentifier::Matrix(MatrixUserIdentifier::new(USERNAME.to_owned()));
    let request = Request::new(LoginInfo::Password(Password::new(
        identifier,
        PASSWORD.to_owned(),
    )));
    // LoginBuilder uses its own 30-second per-request timeout. Send the same
    // SDK endpoint with a short deadline to exercise real timeout errors quickly.
    client
        .send(request)
        .with_request_config(RequestConfig::new().retry_limit(0).timeout(timeout))
        .await
        .unwrap_err()
}

#[tokio::test]
async fn rejected_password_is_a_nonretryable_authentication_error() {
    assert_login_failure(
        LoginResponse::Http(
            403,
            r#"{"errcode":"M_FORBIDDEN","error":"fixture-login-detail"}"#,
        ),
        CoreErrorKind::Authentication,
        false,
    )
    .await;
}

#[tokio::test]
async fn unavailable_password_login_is_a_retryable_network_error() {
    for body in [
        r#"{"errcode":"M_UNKNOWN","error":"fixture-login-detail"}"#,
        "<html>fixture-login-detail</html>",
        r#"{"errcode":"M_FORBIDDEN","error":"fixture-login-detail"}"#,
    ] {
        assert_login_failure(LoginResponse::Http(503, body), CoreErrorKind::Network, true).await;
    }
}

#[tokio::test]
async fn rate_limited_password_login_is_a_retryable_network_error() {
    assert_login_failure(
        LoginResponse::Http(
            429,
            r#"{"errcode":"M_LIMIT_EXCEEDED","error":"fixture-login-detail","retry_after_ms":1}"#,
        ),
        CoreErrorKind::Network,
        true,
    )
    .await;
}

#[tokio::test]
async fn disconnected_password_login_is_a_retryable_network_error() {
    assert_login_failure(LoginResponse::Disconnect, CoreErrorKind::Network, true).await;
}

#[tokio::test]
async fn timed_out_password_login_is_a_retryable_network_error() {
    let server = LoginServer::new(LoginResponse::Stall);
    let http_error = sdk_login_error(&server, Duration::from_millis(100)).await;
    assert!(matches!(&http_error, matrix_sdk::HttpError::Reqwest(error) if error.is_timeout()));
    let error = password_login_error(&matrix_sdk::Error::Http(Box::new(http_error)));
    assert_eq!(server.login_calls.load(Ordering::SeqCst), 1);
    assert_eq!(error.kind, CoreErrorKind::Network);
    assert!(error.retryable);
    assert_safe_message(&error, &server);
}

#[tokio::test]
async fn cached_password_login_errors_keep_the_underlying_classification() {
    for (status, body, kind, retryable) in [
        (
            403,
            r#"{"errcode":"M_FORBIDDEN","error":"fixture-login-detail"}"#,
            CoreErrorKind::Authentication,
            false,
        ),
        (
            429,
            r#"{"errcode":"M_LIMIT_EXCEEDED","error":"fixture-login-detail","retry_after_ms":1}"#,
            CoreErrorKind::Network,
            true,
        ),
    ] {
        let server = LoginServer::new(LoginResponse::Http(status, body));
        let http_error = sdk_login_error(&server, Duration::from_secs(2)).await;
        let cached = matrix_sdk::Error::Http(Box::new(matrix_sdk::HttpError::Cached(Arc::new(
            http_error,
        ))));
        let error = password_login_error(&cached);
        assert_eq!(error.kind, kind);
        assert_eq!(error.retryable, retryable);
        assert_safe_message(&error, &server);
    }
}

#[tokio::test]
async fn disconnected_discovery_before_password_login_is_a_network_error() {
    let server = LoginServer::new(LoginResponse::DiscoveryDisconnect);
    let store = tempfile::tempdir().unwrap();
    let error = match server.login(store.path()).await {
        Err(error) => error,
        Ok(session) => {
            session.shutdown().await;
            panic!("Disconnected discovery unexpectedly produced a session");
        }
    };
    assert_eq!(server.login_calls.load(Ordering::SeqCst), 0);
    assert_eq!(error.kind, CoreErrorKind::Network);
    assert!(error.retryable);
    assert_safe_message(&error, &server);
}

async fn assert_fallback_discovery_failure(response: LoginResponse, retryable: bool) {
    // This fixture returns 404 for well-known, forcing the SDK to try /versions.
    let server = LoginServer::new(response);
    let store = tempfile::tempdir().unwrap();
    let error = match server.login(store.path()).await {
        Err(error) => error,
        Ok(session) => {
            session.shutdown().await;
            panic!("Failed fallback discovery unexpectedly produced a session");
        }
    };
    assert!(server.well_known_calls.load(Ordering::SeqCst) > 0);
    assert!(server.fallback_calls.load(Ordering::SeqCst) > 0);
    assert_eq!(server.login_calls.load(Ordering::SeqCst), 0);
    assert_eq!(error.kind, CoreErrorKind::Network);
    assert_eq!(error.retryable, retryable);
    assert_safe_message(&error, &server);
    if let LoginResponse::FallbackHttp(_, body) = response {
        assert!(
            !error.message.contains(body),
            "discovery error exposed a response body"
        );
    }
}

#[tokio::test]
async fn unavailable_fallback_discovery_after_missing_well_known_is_retryable() {
    for response in [
        LoginResponse::FallbackHttp(
            503,
            r#"{"errcode":"M_UNKNOWN","error":"fixture-login-detail"}"#,
        ),
        LoginResponse::FallbackHttp(503, "<html>fixture-login-detail</html>"),
        LoginResponse::FallbackHttp(
            429,
            r#"{"errcode":"M_LIMIT_EXCEEDED","error":"fixture-login-detail","retry_after_ms":1}"#,
        ),
        LoginResponse::FallbackHttp(429, "<html>fixture-login-detail</html>"),
        LoginResponse::FallbackDisconnect,
    ] {
        assert_fallback_discovery_failure(response, true).await;
    }
}

#[tokio::test]
async fn invalid_fallback_discovery_after_missing_well_known_is_not_retryable() {
    for response in [
        LoginResponse::FallbackHttp(
            404,
            r#"{"errcode":"M_NOT_FOUND","error":"fixture-login-detail"}"#,
        ),
        LoginResponse::FallbackHttp(200, r#"{"versions":false}"#),
    ] {
        assert_fallback_discovery_failure(response, false).await;
    }
}

#[tokio::test]
async fn malformed_password_login_response_is_not_reported_as_bad_credentials() {
    for body in ["fixture-login-detail", r#"{"access_token":false}"#] {
        assert_login_failure(
            LoginResponse::Http(200, body),
            CoreErrorKind::Network,
            false,
        )
        .await;
    }
}

#[tokio::test]
async fn password_login_rejects_an_unusable_store_before_sending_credentials() {
    let server = LoginServer::new(LoginResponse::ChangeDevice);
    let store = tempfile::tempdir().unwrap();
    let path = store.path().join("occupied");
    std::fs::write(&path, "fixture-login-detail").unwrap();
    let error = match server.login(&path).await {
        Err(error) => error,
        Ok(session) => {
            session.shutdown().await;
            panic!("A file cannot be used as the account store directory");
        }
    };
    assert_eq!(error.kind, CoreErrorKind::Storage);
    assert!(!error.retryable);
    assert_eq!(server.login_calls.load(Ordering::SeqCst), 0);
    assert_safe_message(&error, &server);
}

#[tokio::test]
async fn password_login_preserves_sqlite_store_key_failures() {
    const WRONG_SECRET: &str = "fixture-login-wrong-store-secret-at-least-32-bytes";
    let server = LoginServer::new(LoginResponse::ChangeDevice);
    let store = tempfile::tempdir().unwrap();
    let build_store = |secret: &'static str| {
        Client::builder()
            .homeserver_url(&server.origin)
            .server_versions([matrix_sdk::ruma::api::MatrixVersion::V1_15])
            .sqlite_store(store.path(), Some(secret))
            .build()
    };
    let first = tokio::time::timeout(Duration::from_secs(10), build_store(STORE_SECRET))
        .await
        .expect("encrypted fixture store did not initialize")
        .unwrap();
    drop(first);
    let sdk_failure = tokio::time::timeout(Duration::from_secs(10), build_store(WRONG_SECRET))
        .await
        .expect("wrong store key did not finish promptly");
    assert!(matches!(
        sdk_failure,
        Err(matrix_sdk::ClientBuildError::SqliteStore(_))
    ));

    // Exercise the same builder failure through the public password-login path.
    let error = match server
        .login_with_store_secret(store.path(), WRONG_SECRET)
        .await
    {
        Err(error) => error,
        Ok(session) => {
            session.shutdown().await;
            panic!("An incorrect encryption key unexpectedly opened the account store");
        }
    };
    assert_eq!(error.kind, CoreErrorKind::Storage);
    assert!(!error.retryable);
    assert_eq!(server.login_calls.load(Ordering::SeqCst), 0);
    assert_safe_message(&error, &server);
    assert!(!error.message.contains(WRONG_SECRET));
    assert!(!error.message.contains(store.path().to_str().unwrap()));
}

#[tokio::test]
async fn accepted_password_with_mismatched_encryption_store_is_a_storage_error() {
    let server = LoginServer::new(LoginResponse::ChangeDevice);
    let store = tempfile::tempdir().unwrap();
    let first = server.login(store.path()).await.unwrap();
    assert_eq!(server.login_calls.load(Ordering::SeqCst), 1);
    tokio::time::timeout(
        Duration::from_secs(5),
        first
            .client
            .encryption()
            .wait_for_e2ee_initialization_tasks(),
    )
    .await
    .expect("fixture encryption initialization did not settle");
    first.shutdown().await;
    drop(first);

    // Both HTTP login responses succeed. The second device conflicts with the
    // persisted encryption account while SDK receive_login_response initializes it.
    let error = match server.login(store.path()).await {
        Err(error) => error,
        Ok(session) => {
            session.shutdown().await;
            panic!("A different device must not reuse the encryption account");
        }
    };
    assert_eq!(server.login_calls.load(Ordering::SeqCst), 2);
    assert_eq!(error.kind, CoreErrorKind::Storage);
    assert!(!error.retryable);
    assert_safe_message(&error, &server);
}

#[test]
fn sdk_local_password_login_failures_remain_storage_errors() {
    use matrix_sdk::{Error, StoreError};
    use matrix_sdk_crypto::{OlmError, store::CryptoStoreError};

    let errors = [
        Error::StateStore(Box::new(StoreError::InvalidData {
            details: "fixture-login-detail".to_owned(),
        })),
        Error::CryptoStoreError(Box::new(CryptoStoreError::AccountUnset)),
        Error::OlmError(Box::new(OlmError::Store(CryptoStoreError::AccountUnset))),
        Error::BadCryptoStoreState,
        Error::Io(std::io::Error::other("fixture-login-detail")),
        Error::SerdeJson(
            serde_json::from_str::<serde_json::Value>("fixture-login-detail").unwrap_err(),
        ),
    ];
    for sdk_error in errors {
        let error = password_login_error(&sdk_error);
        assert_eq!(error.kind, CoreErrorKind::Storage);
        assert!(!error.retryable);
        assert!(!error.message.contains("fixture-login-detail"));
    }
}
