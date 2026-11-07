//! Exercise browser discovery through the real SDK against an owned loopback server.
use super::*;
use std::{
    io::{Read, Write},
    net::{TcpListener, TcpStream},
    sync::{Arc, Mutex},
    time::Duration,
};

#[derive(Clone, Copy)]
enum MetadataResponse {
    Unavailable,
    Disconnect,
    Unsupported,
    Malformed,
    InvalidIssuer,
    Supported,
    HttpFailure(u16, &'static str),
}

#[derive(Clone, Copy)]
enum LoginResponse {
    Sso,
    Disconnect,
    Http(u16, &'static str),
}

struct DiscoveryServer {
    origin: String,
    requests: Arc<Mutex<Vec<String>>>,
    stop: Arc<AtomicBool>,
    worker: Option<std::thread::JoinHandle<()>>,
}

impl DiscoveryServer {
    fn new(metadata: MetadataResponse) -> Self {
        Self::with_login(metadata, LoginResponse::Sso)
    }

    fn with_login(metadata: MetadataResponse, login: LoginResponse) -> Self {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        listener.set_nonblocking(true).unwrap();
        let origin = format!("http://{}", listener.local_addr().unwrap());
        let requests = Arc::new(Mutex::new(Vec::new()));
        let stop = Arc::new(AtomicBool::new(false));
        let received = requests.clone();
        let stopping = stop.clone();
        let worker = std::thread::spawn(move || {
            while !stopping.load(Ordering::SeqCst) {
                let (mut socket, _) = match listener.accept() {
                    Ok(connection) => connection,
                    Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => {
                        std::thread::sleep(Duration::from_millis(2));
                        continue;
                    }
                    Err(error) => panic!("Could not accept a discovery fixture request: {error}"),
                };
                // Darwin can inherit the listener's nonblocking mode.
                socket.set_nonblocking(false).unwrap();
                socket
                    .set_read_timeout(Some(Duration::from_secs(2)))
                    .unwrap();
                socket
                    .set_write_timeout(Some(Duration::from_secs(2)))
                    .unwrap();
                let Some(path) = request_path(&mut socket) else {
                    continue;
                };
                received.lock().unwrap().push(path.clone());
                let response = if path == "/_matrix/client/versions" {
                    Some((200, r#"{"versions":["v1.15"]}"#.to_owned()))
                } else if path.ends_with("/auth_metadata") {
                    match metadata {
                        MetadataResponse::Unavailable => Some((
                            503,
                            r#"{"errcode":"M_UNKNOWN","error":"fixture metadata unavailable"}"#
                                .to_owned(),
                        )),
                        MetadataResponse::Disconnect => None,
                        MetadataResponse::Unsupported => Some((
                            404,
                            r#"{"errcode":"M_UNRECOGNIZED","error":"unsupported endpoint"}"#
                                .to_owned(),
                        )),
                        MetadataResponse::Malformed => {
                            Some((200, r#"{"issuer":false}"#.to_owned()))
                        }
                        MetadataResponse::InvalidIssuer => {
                            let mut value = valid_metadata();
                            value["issuer"] =
                                serde_json::json!("https://issuer.example.test/#invalid");
                            Some((200, value.to_string()))
                        }
                        MetadataResponse::Supported => Some((200, valid_metadata().to_string())),
                        MetadataResponse::HttpFailure(status, body) => {
                            Some((status, body.to_owned()))
                        }
                    }
                } else if path.ends_with("/login") {
                    // OAuth tests default to working SSO, so a mistaken
                    // fallback cannot pass by returning another error.
                    match login {
                        LoginResponse::Sso => {
                            Some((200, r#"{"flows":[{"type":"m.login.sso"}]}"#.to_owned()))
                        }
                        LoginResponse::Disconnect => None,
                        LoginResponse::Http(status, body) => Some((status, body.to_owned())),
                    }
                } else {
                    // An absent well-known document lets SDK discovery validate
                    // this same loopback homeserver via /versions.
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
            requests,
            stop,
            worker: Some(worker),
        }
    }

    async fn begin(&self, store: &tempfile::TempDir) -> Result<BrowserSignIn, CoreError> {
        tokio::time::timeout(
            Duration::from_secs(20),
            BrowserSignIn::begin(
                self.origin.clone(),
                store.path().to_str().unwrap().to_owned(),
                "disposable-discovery-store-secret-at-least-32-bytes".to_owned(),
                Some("synthetic-browser-client".to_owned()),
            ),
        )
        .await
        .expect("browser discovery did not finish within the fixture deadline")
    }

    fn assert_discovery_without_legacy_login(&self) {
        let requests = self.requests.lock().unwrap();
        assert!(requests.iter().any(|path| path.ends_with("/auth_metadata")));
        assert!(
            !requests.iter().any(|path| path.ends_with("/login")),
            "OAuth discovery must not fall back to legacy login: {requests:?}"
        );
    }
}

impl Drop for DiscoveryServer {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::SeqCst);
        if let Some(worker) = self.worker.take() {
            let result = worker.join();
            if !std::thread::panicking() {
                result.expect("discovery fixture worker failed");
            }
        }
    }
}

fn request_path(socket: &mut TcpStream) -> Option<String> {
    let mut request = Vec::new();
    let mut chunk = [0; 1024];
    while request.len() < 16 * 1024 {
        let count = socket.read(&mut chunk).ok()?;
        if count == 0 {
            return None;
        }
        request.extend_from_slice(&chunk[..count]);
        if request.windows(4).any(|part| part == b"\r\n\r\n") {
            let text = std::str::from_utf8(&request).ok()?;
            return text
                .lines()
                .next()?
                .split_whitespace()
                .nth(1)
                .map(|target| target.split('?').next().unwrap().to_owned());
        }
    }
    None
}

fn valid_metadata() -> serde_json::Value {
    serde_json::json!({
        "issuer": "https://issuer.example.test/",
        "authorization_endpoint": "https://issuer.example.test/authorize",
        "token_endpoint": "https://issuer.example.test/token",
        "revocation_endpoint": "https://issuer.example.test/revoke",
        "response_types_supported": ["code"],
        "response_modes_supported": ["query", "fragment"],
        "grant_types_supported": ["authorization_code", "refresh_token"],
        "code_challenge_methods_supported": ["S256"],
        "token_endpoint_auth_methods_supported": ["none"]
    })
}

async fn assert_discovery_failure(
    response: MetadataResponse,
    expected_kind: CoreErrorKind,
    retryable: bool,
) {
    let server = DiscoveryServer::new(response);
    let store = tempfile::tempdir().unwrap();
    let error = match server.begin(&store).await {
        Err(error) => error,
        Ok(attempt) => {
            attempt.cancel().await;
            panic!("Failed OAuth metadata unexpectedly produced a browser sign-in");
        }
    };
    server.assert_discovery_without_legacy_login();
    assert_eq!(error.kind, expected_kind);
    assert_eq!(error.retryable, retryable);
    assert!(!error.message.contains("fixture"));
    assert!(!error.message.contains(&server.origin));
    assert!(!error.message.contains("issuer.example.test"));
}

#[tokio::test]
async fn unavailable_oauth_metadata_is_retryable_without_legacy_fallback() {
    assert_discovery_failure(MetadataResponse::Unavailable, CoreErrorKind::Network, true).await;

    // Cover proxy-generated failures and rate limits through the real SDK
    // decoder without repeating the production retry delay for every status.
    for (status, body) in [
        (503, "<html>upstream temporarily unavailable</html>"),
        (429, "proxy request limit"),
        (
            429,
            r#"{"errcode":"M_LIMIT_EXCEEDED","error":"fixture request limit","retry_after_ms":1}"#,
        ),
    ] {
        let server = DiscoveryServer::new(MetadataResponse::HttpFailure(status, body));
        let client = Client::builder()
            .homeserver_url(&server.origin)
            .server_versions([matrix_sdk::ruma::api::MatrixVersion::V1_15])
            .request_config(
                matrix_sdk::config::RequestConfig::new()
                    .retry_limit(0)
                    .timeout(Duration::from_secs(2)),
            )
            .build()
            .await
            .unwrap();
        let sdk_error = client.oauth().server_metadata().await.unwrap_err();
        let error = discovery_error(&sdk_error);
        assert_eq!(error.kind, CoreErrorKind::Network, "HTTP {status}");
        assert!(error.retryable, "HTTP {status}");
        assert!(!error.message.contains(body));
        assert!(!error.message.contains(&server.origin));
        server.assert_discovery_without_legacy_login();
    }
}

#[tokio::test]
async fn disconnected_oauth_metadata_is_retryable_without_legacy_fallback() {
    assert_discovery_failure(MetadataResponse::Disconnect, CoreErrorKind::Network, true).await;
}

#[tokio::test]
async fn explicitly_unsupported_oauth_metadata_allows_legacy_sso() {
    let server = DiscoveryServer::new(MetadataResponse::Unsupported);
    let store = tempfile::tempdir().unwrap();
    let attempt = server.begin(&store).await.unwrap();
    assert!(attempt.state.is_none());
    assert!(attempt.legacy_state.is_some());
    let authorization = Url::parse(&attempt.authorization_url()).unwrap();
    assert!(authorization.path().ends_with("/login/sso/redirect"));
    let callback = authorization
        .query_pairs()
        .find_map(|(name, value)| (name == "redirectUrl").then(|| value.into_owned()))
        .expect("legacy SSO callback");
    let callback = Url::parse(&callback).unwrap();
    assert!(validate_legacy_state(&callback, attempt.legacy_state.as_ref().unwrap()).is_ok());
    let requests = server.requests.lock().unwrap().clone();
    assert!(requests.iter().any(|path| path.ends_with("/auth_metadata")));
    assert!(requests.iter().any(|path| path.ends_with("/login")));
    attempt.cancel().await;
}

async fn legacy_login_failure(response: LoginResponse) -> CoreError {
    let server = DiscoveryServer::with_login(MetadataResponse::Unsupported, response);
    let store = tempfile::tempdir().unwrap();
    let error = match server.begin(&store).await {
        Err(error) => error,
        Ok(attempt) => {
            attempt.cancel().await;
            panic!("Failed legacy login lookup unexpectedly produced a browser sign-in");
        }
    };
    let requests = server.requests.lock().unwrap();
    assert!(requests.iter().any(|path| path.ends_with("/auth_metadata")));
    assert!(requests.iter().any(|path| path.ends_with("/login")));
    assert!(!error.message.contains("fixture"));
    assert!(!error.message.contains(&server.origin));
    assert!(!error.message.contains(store.path().to_str().unwrap()));
    assert!(!error.message.contains("account session"));
    assert!(error.message.contains("sign-in"));
    error
}

#[tokio::test]
async fn legacy_login_lookup_transport_failures_are_retryable() {
    for response in [
        LoginResponse::Http(
            503,
            r#"{"errcode":"M_UNKNOWN","error":"fixture login unavailable"}"#,
        ),
        LoginResponse::Http(
            429,
            r#"{"errcode":"M_LIMIT_EXCEEDED","error":"fixture login rate limit","retry_after_ms":1}"#,
        ),
        LoginResponse::Disconnect,
    ] {
        let error = legacy_login_failure(response).await;
        assert_eq!(error.kind, CoreErrorKind::Network);
        assert!(error.retryable);
    }
}

#[tokio::test]
async fn legacy_login_lookup_invalid_responses_are_nonretryable() {
    for response in [
        LoginResponse::Http(200, "fixture malformed login response"),
        LoginResponse::Http(
            404,
            r#"{"errcode":"M_UNRECOGNIZED","error":"fixture endpoint unsupported"}"#,
        ),
        LoginResponse::Http(
            403,
            r#"{"errcode":"M_FORBIDDEN","error":"fixture lookup refused"}"#,
        ),
    ] {
        let error = legacy_login_failure(response).await;
        assert_eq!(error.kind, CoreErrorKind::Network);
        assert!(!error.retryable);
    }
}

#[tokio::test]
async fn legacy_login_without_sso_still_reports_browser_sign_in_as_unsupported() {
    let error = legacy_login_failure(LoginResponse::Http(
        200,
        r#"{"flows":[{"type":"m.login.password"}]}"#,
    ))
    .await;
    assert_eq!(error.kind, CoreErrorKind::Authentication);
    assert!(!error.retryable);
    assert!(error.message.contains("does not offer browser sign-in"));
}

#[tokio::test]
async fn malformed_oauth_metadata_stops_without_legacy_fallback() {
    for response in [
        MetadataResponse::Malformed,
        MetadataResponse::HttpFailure(200, "not JSON metadata"),
        MetadataResponse::HttpFailure(404, "<html>not found</html>"),
        MetadataResponse::HttpFailure(
            403,
            r#"{"errcode":"M_FORBIDDEN","error":"fixture access denied"}"#,
        ),
    ] {
        assert_discovery_failure(response, CoreErrorKind::Authentication, false).await;
    }
}

#[tokio::test]
async fn invalid_oauth_issuer_stops_without_legacy_fallback() {
    assert_discovery_failure(
        MetadataResponse::InvalidIssuer,
        CoreErrorKind::Authentication,
        false,
    )
    .await;
}

#[test]
fn insecure_oauth_metadata_is_not_classified_as_a_retryable_transport_failure() {
    use matrix_sdk::{
        authentication::oauth::error::OAuthDiscoveryError,
        ruma::api::client::discovery::get_authorization_server_metadata::v1::AuthorizationServerMetadata,
    };

    // SDK clients using HTTP loopback intentionally permit HTTP OAuth URLs.
    // Exercise the same strict SDK metadata validator used by HTTPS accounts.
    let mut json = valid_metadata();
    json["authorization_endpoint"] = serde_json::json!("http://issuer.example.test/authorize");
    let metadata: AuthorizationServerMetadata = serde_json::from_value(json).unwrap();
    let validation = metadata.validate_urls().unwrap_err();
    let error = discovery_error(&OAuthDiscoveryError::Validation(validation));
    assert_eq!(error.kind, CoreErrorKind::Authentication);
    assert!(!error.retryable);
    assert!(!error.message.contains("issuer.example.test"));
}

#[tokio::test]
async fn supported_oauth_metadata_keeps_the_authorization_code_flow() {
    let server = DiscoveryServer::new(MetadataResponse::Supported);
    let store = tempfile::tempdir().unwrap();
    let attempt = server.begin(&store).await.unwrap();
    server.assert_discovery_without_legacy_login();
    assert!(attempt.state.is_some());
    assert!(attempt.legacy_state.is_none());
    let authorization = Url::parse(&attempt.authorization_url()).unwrap();
    assert_eq!(authorization.scheme(), "https");
    assert_eq!(authorization.host_str(), Some("issuer.example.test"));
    assert_eq!(authorization.path(), "/authorize");
    let parameters: std::collections::HashMap<_, _> = authorization.query_pairs().collect();
    assert_eq!(parameters["response_type"], "code");
    assert_eq!(parameters["client_id"], "synthetic-browser-client");
    assert_eq!(parameters["redirect_uri"], AUTH_CALLBACK);
    assert_eq!(parameters["code_challenge_method"], "S256");
    attempt.cancel().await;
}
