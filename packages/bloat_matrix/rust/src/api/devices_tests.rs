//! Device-removal attempts use real SDK UIAA requests against owned loopback.
use super::*;
use matrix_sdk::{
    authentication::{SessionTokens, matrix::MatrixSession},
    config::RequestConfig,
    ruma::{UserId, api::MatrixVersion},
};
use serde_json::{Value, json};
use std::{
    collections::HashMap,
    io::{Read, Write},
    net::{TcpListener, TcpStream},
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
    time::Duration,
};
use tokio::sync::Notify;

const PASSWORD: &str = "synthetic-device-password";

#[derive(Clone, Copy)]
enum Mode {
    Password,
    Immediate,
    Unsupported,
    BeginResponse(u16, &'static str),
    InvalidBeginResponse,
    HoldBegin,
    UnavailableSubmit,
    SubmitResponse(u16, &'static str),
    SubmitChallenge(Option<&'static str>),
    HoldSubmit,
}

struct State {
    mode: Mode,
    begun: Vec<String>,
    challenges: HashMap<String, String>,
    submitted: Vec<(String, Option<String>)>,
}

pub(crate) struct Fixture {
    origin: String,
    state: Arc<Mutex<State>>,
    submitted: Arc<Notify>,
    release: Arc<AtomicBool>,
    stop: Arc<AtomicBool>,
    worker: Option<std::thread::JoinHandle<()>>,
}

impl Fixture {
    fn new(mode: Mode) -> Self {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        listener.set_nonblocking(true).unwrap();
        let origin = format!("http://{}", listener.local_addr().unwrap());
        let state = Arc::new(Mutex::new(State {
            mode,
            begun: Vec::new(),
            challenges: HashMap::new(),
            submitted: Vec::new(),
        }));
        let submitted = Arc::new(Notify::new());
        let release = Arc::new(AtomicBool::new(false));
        let stop = Arc::new(AtomicBool::new(false));
        let serving = state.clone();
        let accepted = submitted.clone();
        let released = release.clone();
        let stopping = stop.clone();
        let worker = std::thread::spawn(move || {
            while !stopping.load(Ordering::SeqCst) {
                let (mut socket, _) = match listener.accept() {
                    Ok(connection) => connection,
                    Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => {
                        std::thread::sleep(Duration::from_millis(2));
                        continue;
                    }
                    Err(error) => panic!("Device fixture accept failed: {error}"),
                };
                socket.set_nonblocking(false).unwrap();
                socket
                    .set_read_timeout(Some(Duration::from_secs(2)))
                    .unwrap();
                socket
                    .set_write_timeout(Some(Duration::from_secs(2)))
                    .unwrap();
                let Some((path, request)) = receive(&mut socket) else {
                    continue;
                };
                let (status, body, held) = if path.ends_with("/delete_devices") {
                    serving.lock().unwrap().delete(request)
                } else {
                    (
                        404,
                        json!({"errcode":"M_NOT_FOUND","error":"fixture metadata absent"}),
                        false,
                    )
                };
                if held {
                    accepted.notify_one();
                    let until = std::time::Instant::now() + Duration::from_secs(3);
                    while !released.load(Ordering::SeqCst)
                        && !stopping.load(Ordering::SeqCst)
                        && std::time::Instant::now() < until
                    {
                        std::thread::sleep(Duration::from_millis(2));
                    }
                }
                let body = body.to_string();
                let _ = write!(
                    socket,
                    "HTTP/1.1 {status} Fixture\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                    body.len()
                );
            }
        });
        Self {
            origin,
            state,
            submitted,
            release,
            stop,
            worker: Some(worker),
        }
    }

    async fn session(&self) -> ChatSession {
        self.session_with_timeout(Duration::from_secs(2)).await
    }

    async fn session_with_timeout(&self, timeout: Duration) -> ChatSession {
        let client = Client::builder()
            .homeserver_url(&self.origin)
            .server_versions([MatrixVersion::V1_15])
            .with_encryption_settings(matrix_sdk::encryption::EncryptionSettings {
                auto_enable_cross_signing: false,
                auto_enable_backups: false,
                ..Default::default()
            })
            .request_config(RequestConfig::new().retry_limit(0).timeout(timeout))
            .build()
            .await
            .unwrap();
        client
            .restore_session(MatrixSession {
                meta: matrix_sdk::SessionMeta {
                    user_id: UserId::parse("@fixture:localhost").unwrap(),
                    device_id: "CURRENT".into(),
                },
                tokens: SessionTokens {
                    access_token: "synthetic-device-token".to_owned(),
                    refresh_token: None,
                },
            })
            .await
            .unwrap();
        ChatSession::from_client(client).await.unwrap()
    }

    async fn wait_for_submit(&self) {
        tokio::time::timeout(Duration::from_secs(2), self.submitted.notified())
            .await
            .expect("fixture did not receive the submitted password");
    }
}

impl Drop for Fixture {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::SeqCst);
        if let Some(worker) = self.worker.take() {
            let result = worker.join();
            if !std::thread::panicking() {
                result.expect("device fixture worker failed");
            }
        }
    }
}

impl State {
    fn delete(&mut self, request: Value) -> (u16, Value, bool) {
        let device = request["devices"][0].as_str().unwrap().to_owned();
        if request.get("auth").is_none() {
            self.begun.push(device.clone());
            if let Mode::BeginResponse(status, code) = self.mode {
                return (
                    status,
                    json!({
                        "errcode":code,
                        "error":format!("fixture response {PASSWORD} synthetic-device-token"),
                        "retry_after_ms":1,
                    }),
                    false,
                );
            }
            if matches!(self.mode, Mode::InvalidBeginResponse) {
                return (400, json!("fixture invalid response"), false);
            }
            if matches!(self.mode, Mode::HoldBegin) {
                return (
                    503,
                    json!({"errcode":"M_UNKNOWN","error":"fixture unavailable"}),
                    true,
                );
            }
            if matches!(self.mode, Mode::Immediate) {
                return (200, json!({}), false);
            }
            let session = format!("challenge-{}", self.begun.len());
            self.challenges.insert(session.clone(), device);
            let stage = if matches!(self.mode, Mode::Unsupported) {
                "m.login.sso"
            } else {
                "m.login.password"
            };
            return (
                401,
                json!({"session":session,"flows":[{"stages":[stage]}],"params":{}}),
                false,
            );
        }
        let auth = &request["auth"];
        let session = auth["session"].as_str().map(str::to_owned);
        self.submitted.push((device.clone(), session.clone()));
        if matches!(self.mode, Mode::UnavailableSubmit) {
            return (
                503,
                json!({"errcode":"M_UNKNOWN","error":"fixture unavailable"}),
                false,
            );
        }
        if let Mode::SubmitResponse(status, code) = self.mode {
            return (
                status,
                json!({
                    "errcode":code,
                    "error":format!("fixture response {PASSWORD} synthetic-device-token"),
                    "retry_after_ms":1,
                }),
                false,
            );
        }
        if let Mode::SubmitChallenge(code) = self.mode {
            let mut response = json!({
                "session":session,
                "flows":[{"stages":["m.login.password"]}],
                "params":{},
            });
            if let Some(code) = code {
                response["errcode"] = json!(code);
                response["error"] = json!(format!("fixture response {PASSWORD}"));
                response["retry_after_ms"] = json!(1);
            }
            return (401, response, false);
        }
        let valid = session
            .as_ref()
            .and_then(|key| self.challenges.remove(key))
            .as_deref()
            == Some(device.as_str());
        if valid && auth["password"] == PASSWORD {
            (200, json!({}), matches!(self.mode, Mode::HoldSubmit))
        } else {
            (
                401,
                json!({"session":session,"flows":[{"stages":["m.login.password"]}],"params":{},"errcode":"M_FORBIDDEN","error":"fixture rejected password"}),
                false,
            )
        }
    }
}

fn receive(socket: &mut TcpStream) -> Option<(String, Value)> {
    let mut bytes = Vec::new();
    let mut chunk = [0; 1024];
    while bytes.len() < 64 * 1024 {
        let count = socket.read(&mut chunk).ok()?;
        if count == 0 {
            return None;
        }
        bytes.extend_from_slice(&chunk[..count]);
        let Some(end) = bytes.windows(4).position(|part| part == b"\r\n\r\n") else {
            continue;
        };
        let headers = std::str::from_utf8(&bytes[..end]).ok()?;
        let length = headers
            .lines()
            .find_map(|line| {
                let (key, value) = line.split_once(':')?;
                key.eq_ignore_ascii_case("content-length")
                    .then(|| value.trim().parse::<usize>().ok())
                    .flatten()
            })
            .unwrap_or(0);
        if bytes.len() >= end + 4 + length {
            let path = headers
                .lines()
                .next()?
                .split_whitespace()
                .nth(1)?
                .split('?')
                .next()?
                .to_owned();
            let body = if length == 0 {
                Value::Null
            } else {
                serde_json::from_slice(&bytes[end + 4..end + 4 + length]).ok()?
            };
            return Some((path, body));
        }
    }
    None
}

async fn begin(session: &ChatSession) -> DeviceRemovalAttempt {
    tokio::time::timeout(
        Duration::from_secs(3),
        session.begin_device_removal("OTHER".to_owned()),
    )
    .await
    .expect("device-removal begin timed out")
    .unwrap()
    .expect("expected password challenge")
}

async fn submit(attempt: &DeviceRemovalAttempt, password: &str) -> Result<(), CoreError> {
    tokio::time::timeout(
        Duration::from_secs(3),
        attempt.submit_password(password.to_owned()),
    )
    .await
    .expect("device-removal submit timed out")
}

fn assert_consumed(attempt: &DeviceRemovalAttempt) {
    assert!(attempt.pending.lock().unwrap().is_none());
}

// Keep FFI lifecycle tests on the same owned loopback server without exposing
// fixture controls or production challenge internals outside test builds.
pub(crate) async fn fixture_session() -> (Fixture, ChatSession, Client) {
    let fixture = Fixture::new(Mode::Password);
    let session = fixture.session().await;
    let client = (*session.client).clone();
    (fixture, session, client)
}

pub(crate) fn has_pending_challenge(attempt: &DeviceRemovalAttempt) -> bool {
    attempt.pending.lock().unwrap().is_some()
}

#[tokio::test]
async fn initial_device_removal_classifies_http_failures_without_password_blame() {
    for (status, code, kind, retryable) in [
        (401, "M_UNKNOWN_TOKEN", CoreErrorKind::SessionExpired, false),
        (403, "M_FORBIDDEN", CoreErrorKind::Network, false),
        (401, "M_UNAUTHORIZED", CoreErrorKind::Network, false),
        (404, "M_UNRECOGNIZED", CoreErrorKind::Network, false),
        (405, "M_UNRECOGNIZED", CoreErrorKind::Network, false),
        (400, "M_BAD_JSON", CoreErrorKind::Network, false),
        (429, "M_LIMIT_EXCEEDED", CoreErrorKind::Network, true),
        (503, "M_UNKNOWN", CoreErrorKind::Network, true),
        (503, "M_FORBIDDEN", CoreErrorKind::Network, true),
        (503, "M_UNKNOWN_TOKEN", CoreErrorKind::Network, true),
    ] {
        let fixture = Fixture::new(Mode::BeginResponse(status, code));
        let session = fixture.session().await;
        let error = match session.begin_device_removal("OTHER".to_owned()).await {
            Err(error) => error,
            Ok(_) => panic!("HTTP {status} {code} should fail before creating an attempt"),
        };
        assert_eq!(error.kind, kind, "HTTP {status} {code}");
        assert_eq!(error.retryable, retryable, "HTTP {status} {code}");
        assert!(!error.message.contains("password"));
        assert!(!error.message.contains("synthetic-device-token"));
        assert!(!error.message.contains("fixture response"));
        assert!(!error.message.contains(&fixture.origin));
        {
            let mut state = fixture.state.lock().unwrap();
            assert_eq!(state.begun, ["OTHER"]);
            assert!(state.submitted.is_empty());
            assert!(state.challenges.is_empty());
            state.mode = Mode::Password;
        }
        let retry = begin(&session).await;
        submit(&retry, PASSWORD).await.unwrap();
        assert_consumed(&retry);
        let state = fixture.state.lock().unwrap();
        assert_eq!(state.begun, ["OTHER", "OTHER"]);
        assert_eq!(
            state.submitted,
            [("OTHER".to_owned(), Some("challenge-2".to_owned()))]
        );
        assert!(state.challenges.is_empty());
    }
}

#[tokio::test]
async fn initial_device_removal_rejects_malformed_responses_without_retaining_a_challenge() {
    let fixture = Fixture::new(Mode::InvalidBeginResponse);
    let session = fixture.session().await;
    let error = match session.begin_device_removal("OTHER".to_owned()).await {
        Err(error) => error,
        Ok(_) => panic!("malformed response should not create an attempt"),
    };
    assert_eq!(error.kind, CoreErrorKind::Network);
    assert!(!error.retryable);
    assert!(!error.message.contains("fixture"));
    assert!(!error.message.contains("password"));
    let state = fixture.state.lock().unwrap();
    assert_eq!(state.begun, ["OTHER"]);
    assert!(state.submitted.is_empty());
    assert!(state.challenges.is_empty());
}

#[tokio::test]
async fn initial_device_removal_timeout_stays_retryable_without_password_blame() {
    let fixture = Fixture::new(Mode::HoldBegin);
    let session = fixture
        .session_with_timeout(Duration::from_millis(250))
        .await;
    let error = match session.begin_device_removal("OTHER".to_owned()).await {
        Err(error) => error,
        Ok(_) => panic!("timed out request should not create an attempt"),
    };
    fixture.release.store(true, Ordering::SeqCst);
    assert_eq!(error.kind, CoreErrorKind::Network);
    assert!(error.retryable);
    assert!(!error.message.contains("password"));
    assert!(!error.message.contains(&fixture.origin));
    let state = fixture.state.lock().unwrap();
    assert_eq!(state.begun, ["OTHER"]);
    assert!(state.submitted.is_empty());
    assert!(state.challenges.is_empty());
}

#[tokio::test]
async fn device_password_submission_uses_its_owned_challenge_once() {
    let fixture = Fixture::new(Mode::Password);
    let session = fixture.session().await;
    let attempt = begin(&session).await;
    submit(&attempt, PASSWORD).await.unwrap();
    assert_consumed(&attempt);
    assert_eq!(
        submit(&attempt, PASSWORD).await.unwrap_err().kind,
        CoreErrorKind::Closed
    );
    let state = fixture.state.lock().unwrap();
    assert_eq!(state.begun, ["OTHER"]);
    assert_eq!(
        state.submitted,
        [("OTHER".to_owned(), Some("challenge-1".to_owned()))]
    );
}

#[tokio::test]
async fn wrong_password_consumes_attempt_and_retry_gets_a_fresh_challenge() {
    let fixture = Fixture::new(Mode::Password);
    let session = fixture.session().await;
    let first = begin(&session).await;
    let error = submit(&first, "synthetic-wrong-password")
        .await
        .unwrap_err();
    assert_eq!(error.kind, CoreErrorKind::Authentication);
    assert!(error.retryable);
    assert!(error.message.contains("password"));
    assert!(!error.message.contains("synthetic-wrong-password"));
    assert_consumed(&first);
    assert_eq!(
        submit(&first, PASSWORD).await.unwrap_err().kind,
        CoreErrorKind::Closed
    );
    let retry = begin(&session).await;
    submit(&retry, PASSWORD).await.unwrap();
    assert_consumed(&retry);
    let state = fixture.state.lock().unwrap();
    assert_eq!(state.begun.len(), 2);
    assert_eq!(
        state
            .submitted
            .iter()
            .map(|(_, token)| token.as_deref())
            .collect::<Vec<_>>(),
        [Some("challenge-1"), Some("challenge-2")]
    );
}

#[tokio::test]
async fn device_password_submission_classifies_http_failures_without_exposing_response_bodies() {
    for (status, code, kind, retryable) in [
        (503, "M_UNKNOWN", CoreErrorKind::Network, true),
        (503, "M_FORBIDDEN", CoreErrorKind::Network, true),
        (503, "M_UNKNOWN_TOKEN", CoreErrorKind::Network, true),
        (429, "M_LIMIT_EXCEEDED", CoreErrorKind::Network, true),
        (401, "M_UNKNOWN_TOKEN", CoreErrorKind::SessionExpired, false),
        (400, "M_BAD_JSON", CoreErrorKind::Network, false),
    ] {
        let fixture = Fixture::new(Mode::SubmitResponse(status, code));
        let session = fixture.session().await;
        let attempt = begin(&session).await;
        let error = submit(&attempt, PASSWORD).await.unwrap_err();
        assert_eq!(error.kind, kind, "HTTP {status} {code}");
        assert_eq!(error.retryable, retryable, "HTTP {status} {code}");
        assert!(!error.message.contains("password"));
        assert!(!error.message.contains("synthetic-device-token"));
        assert!(!error.message.contains("fixture response"));
        assert_consumed(&attempt);
        assert_eq!(
            submit(&attempt, PASSWORD).await.unwrap_err().kind,
            CoreErrorKind::Closed
        );
        assert_eq!(fixture.state.lock().unwrap().submitted.len(), 1);
    }
}

#[tokio::test]
async fn device_password_submission_distinguishes_further_authentication_and_uiaa_rate_limits() {
    for (code, kind) in [
        (None, CoreErrorKind::Authentication),
        (Some("M_LIMIT_EXCEEDED"), CoreErrorKind::Network),
    ] {
        let fixture = Fixture::new(Mode::SubmitChallenge(code));
        let session = fixture.session().await;
        let attempt = begin(&session).await;
        let error = submit(&attempt, PASSWORD).await.unwrap_err();
        assert_eq!(error.kind, kind);
        assert!(error.retryable);
        assert!(!error.message.contains("password"));
        assert!(!error.message.contains("fixture response"));
        assert_consumed(&attempt);
        assert_eq!(fixture.state.lock().unwrap().submitted.len(), 1);
    }
}

#[tokio::test]
async fn device_removal_cached_and_refresh_failures_preserve_both_phase_policies() {
    for (status, code, kind, retryable) in [
        (503, "M_UNKNOWN", CoreErrorKind::Network, true),
        (503, "M_FORBIDDEN", CoreErrorKind::Network, true),
        (503, "M_UNKNOWN_TOKEN", CoreErrorKind::Network, true),
        (401, "M_UNKNOWN_TOKEN", CoreErrorKind::SessionExpired, false),
        (403, "M_FORBIDDEN", CoreErrorKind::Network, false),
        (401, "M_UNAUTHORIZED", CoreErrorKind::Network, false),
        (404, "M_UNRECOGNIZED", CoreErrorKind::Network, false),
    ] {
        let fixture = Fixture::new(Mode::SubmitResponse(status, code));
        let session = fixture.session().await;
        let auth = uiaa::Password::new(
            uiaa::UserIdentifier::Matrix(uiaa::MatrixUserIdentifier::new(
                "@fixture:localhost".to_owned(),
            )),
            PASSWORD.to_owned(),
        );
        let error = Arc::new(
            session
                .client
                .delete_devices(&["OTHER".into()], Some(uiaa::AuthData::Password(auth)))
                .await
                .unwrap_err(),
        );
        for password_submitted in [false, true] {
            for (refresh, cached) in [(false, true), (true, false), (true, true)] {
                let wrapped = if refresh {
                    let refresh = HttpError::RefreshToken(
                        matrix_sdk::RefreshTokenError::MatrixAuth(error.clone()),
                    );
                    if cached {
                        HttpError::Cached(Arc::new(refresh))
                    } else {
                        refresh
                    }
                } else {
                    HttpError::Cached(error.clone())
                };
                let password_rejected = password_submitted
                    && !refresh
                    && matches!(status, 401 | 403)
                    && matches!(code, "M_FORBIDDEN" | "M_UNAUTHORIZED");
                let (kind, retryable) = if password_rejected {
                    (CoreErrorKind::Authentication, true)
                } else if refresh && kind != CoreErrorKind::SessionExpired {
                    (CoreErrorKind::Network, true)
                } else {
                    (kind.clone(), retryable)
                };
                let mapped = removal_error(wrapped, password_submitted);
                let context = format!(
                    "HTTP {status} {code}, password={password_submitted}, refresh={refresh}, cached={cached}"
                );
                assert_eq!(mapped.kind, kind, "{context}");
                assert_eq!(mapped.retryable, retryable, "{context}");
                assert_eq!(mapped.message.contains("password"), password_rejected);
                assert!(!mapped.message.contains("synthetic-device-token"));
                assert!(!mapped.message.contains("fixture response"));
            }
        }
    }
}

#[test]
fn device_removal_oauth_and_missing_refresh_failures_preserve_both_phase_policies() {
    use matrix_sdk::{
        RefreshTokenError,
        authentication::oauth::error::{
            BasicErrorResponse, BasicErrorResponseType, OAuthError, RequestTokenError,
        },
    };
    for password_submitted in [false, true] {
        for code in [
            BasicErrorResponseType::InvalidGrant,
            BasicErrorResponseType::InvalidClient,
            BasicErrorResponseType::Extension("temporarily_unavailable".into()),
        ] {
            let expired = code == BasicErrorResponseType::InvalidGrant;
            let oauth = OAuthError::RefreshToken(RequestTokenError::ServerResponse(
                BasicErrorResponse::new(code, None, None),
            ));
            let error = HttpError::Cached(Arc::new(HttpError::RefreshToken(
                RefreshTokenError::OAuth(Arc::new(oauth)),
            )));
            let mapped = removal_error(error, password_submitted);
            assert_eq!(
                mapped.kind,
                if expired {
                    CoreErrorKind::SessionExpired
                } else {
                    CoreErrorKind::Network
                }
            );
            assert_eq!(mapped.retryable, !expired);
            assert!(!mapped.message.contains("password"));
        }
        let mapped = removal_error(
            HttpError::RefreshToken(RefreshTokenError::RefreshTokenRequired),
            password_submitted,
        );
        assert_eq!(mapped.kind, CoreErrorKind::Network);
        assert!(mapped.retryable);
        assert!(!mapped.message.contains("password"));
    }
}

#[tokio::test]
async fn device_password_submission_timeout_is_retryable_without_blame_on_credentials() {
    let fixture = Fixture::new(Mode::HoldSubmit);
    let session = fixture
        .session_with_timeout(Duration::from_millis(250))
        .await;
    let attempt = begin(&session).await;
    let error = submit(&attempt, PASSWORD).await.unwrap_err();
    fixture.release.store(true, Ordering::SeqCst);
    assert_eq!(error.kind, CoreErrorKind::Network);
    assert!(error.retryable);
    assert!(!error.message.contains("password"));
    assert!(!error.message.contains(&fixture.origin));
    assert_consumed(&attempt);
    assert_eq!(fixture.state.lock().unwrap().submitted.len(), 1);
}

#[tokio::test]
async fn cancelled_device_challenge_is_cleared_without_submitting_authentication() {
    let fixture = Fixture::new(Mode::Password);
    let session = fixture.session().await;
    let attempt = begin(&session).await;
    attempt.cancel();
    attempt.cancel();
    assert_consumed(&attempt);
    assert_eq!(
        submit(&attempt, PASSWORD).await.unwrap_err().kind,
        CoreErrorKind::Closed
    );
    assert!(fixture.state.lock().unwrap().submitted.is_empty());
    let retry = begin(&session).await;
    submit(&retry, PASSWORD).await.unwrap();
    assert_eq!(fixture.state.lock().unwrap().submitted.len(), 1);
}

#[tokio::test]
async fn invalid_password_and_network_failure_also_consume_the_attempt() {
    let fixture = Fixture::new(Mode::Password);
    let session = fixture.session().await;
    for invalid in [String::new(), "x".repeat(32001)] {
        let attempt = begin(&session).await;
        assert_eq!(
            submit(&attempt, &invalid).await.unwrap_err().kind,
            CoreErrorKind::InvalidInput
        );
        assert_consumed(&attempt);
        assert_eq!(
            submit(&attempt, PASSWORD).await.unwrap_err().kind,
            CoreErrorKind::Closed
        );
    }
    assert!(fixture.state.lock().unwrap().submitted.is_empty());
    fixture.state.lock().unwrap().mode = Mode::UnavailableSubmit;
    let attempt = begin(&session).await;
    assert!(submit(&attempt, PASSWORD).await.is_err());
    assert_consumed(&attempt);
    assert_eq!(
        submit(&attempt, PASSWORD).await.unwrap_err().kind,
        CoreErrorKind::Closed
    );
    fixture.state.lock().unwrap().mode = Mode::Password;
    let retry = begin(&session).await;
    submit(&retry, PASSWORD).await.unwrap();
    assert_eq!(fixture.state.lock().unwrap().submitted.len(), 2);
}

#[tokio::test]
async fn immediate_removal_and_unsupported_flows_do_not_retain_attempts() {
    let fixture = Fixture::new(Mode::Immediate);
    let session = fixture.session().await;
    assert!(
        session
            .begin_device_removal("OTHER".to_owned())
            .await
            .unwrap()
            .is_none()
    );
    fixture.state.lock().unwrap().mode = Mode::Unsupported;
    let error = match session.begin_device_removal("OTHER".to_owned()).await {
        Err(error) => error,
        Ok(_) => panic!("unsupported UIAA should not return an attempt"),
    };
    assert_eq!(error.kind, CoreErrorKind::Authentication);
    assert!(fixture.state.lock().unwrap().submitted.is_empty());
    for id in ["", "CURRENT"] {
        assert!(session.begin_device_removal(id.to_owned()).await.is_err());
    }
    assert_eq!(fixture.state.lock().unwrap().begun.len(), 2);
}

#[tokio::test]
async fn concurrent_device_password_submissions_send_at_most_once() {
    let fixture = Fixture::new(Mode::Password);
    let session = fixture.session().await;
    let attempt = begin(&session).await;
    let (first, second) = tokio::join!(submit(&attempt, PASSWORD), submit(&attempt, PASSWORD));
    assert_eq!(usize::from(first.is_ok()) + usize::from(second.is_ok()), 1);
    assert_consumed(&attempt);
    assert_eq!(fixture.state.lock().unwrap().submitted.len(), 1);
}

#[tokio::test]
async fn cancellation_or_parent_closure_stops_an_inflight_submission() {
    for close_parent in [false, true] {
        let fixture = Fixture::new(Mode::HoldSubmit);
        let session = fixture.session().await;
        let attempt = Arc::new(begin(&session).await);
        let sending = attempt.clone();
        let task = tokio::spawn(async move { sending.submit_password(PASSWORD.to_owned()).await });
        fixture.wait_for_submit().await;
        if close_parent {
            session.stop.cancel();
        } else {
            attempt.cancel();
        }
        let error = tokio::time::timeout(Duration::from_millis(500), task)
            .await
            .expect("cancellation waited for the HTTP reply")
            .unwrap()
            .unwrap_err();
        assert_eq!(error.kind, CoreErrorKind::Closed);
        assert_consumed(&attempt);
        assert_eq!(
            submit(&attempt, PASSWORD).await.unwrap_err().kind,
            CoreErrorKind::Closed
        );
        assert_eq!(fixture.state.lock().unwrap().submitted.len(), 1);
        fixture.release.store(true, Ordering::SeqCst);
        if close_parent {
            assert!(
                session
                    .begin_device_removal("OTHER".to_owned())
                    .await
                    .is_err()
            );
            assert_eq!(fixture.state.lock().unwrap().begun.len(), 1);
        }
    }
}

#[tokio::test]
async fn dropping_an_inflight_submit_cannot_leave_a_reusable_challenge() {
    let fixture = Fixture::new(Mode::HoldSubmit);
    let session = fixture.session().await;
    let attempt = Arc::new(begin(&session).await);
    let sending = attempt.clone();
    let task = tokio::spawn(async move { sending.submit_password(PASSWORD.to_owned()).await });
    fixture.wait_for_submit().await;
    task.abort();
    assert!(task.await.unwrap_err().is_cancelled());
    assert_consumed(&attempt);
    assert_eq!(
        submit(&attempt, PASSWORD).await.unwrap_err().kind,
        CoreErrorKind::Closed
    );
    assert_eq!(fixture.state.lock().unwrap().submitted.len(), 1);
    fixture.release.store(true, Ordering::SeqCst);
    let retry = begin(&session).await;
    submit(&retry, PASSWORD).await.unwrap();
    assert_eq!(fixture.state.lock().unwrap().begun.len(), 2);
}

#[tokio::test]
async fn parent_close_or_drop_invalidates_an_unsubmitted_challenge() {
    for drop_parent in [false, true] {
        let fixture = Fixture::new(Mode::Password);
        let session = fixture.session().await;
        let attempt = begin(&session).await;
        if drop_parent {
            drop(session);
        } else {
            session.shutdown().await;
        }
        assert_eq!(
            submit(&attempt, PASSWORD).await.unwrap_err().kind,
            CoreErrorKind::Closed
        );
        assert_consumed(&attempt);
        assert!(fixture.state.lock().unwrap().submitted.is_empty());
    }
}
