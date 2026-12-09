//! Receipt failures through the real SDK, with no external account or server.
use super::super::{errors::read_state_error, read_state::read_timeline_error};
use super::*;
use matrix_sdk::{
    Error, HttpError, RefreshTokenError,
    authentication::{SessionTokens, matrix::MatrixSession},
    config::RequestConfig,
    ruma::{api::MatrixVersion, event_id, events::receipt::ReceiptThread},
};
use serde_json::{Value, json};
use std::{io::Write, net::TcpListener, sync::Mutex as StdMutex};

const ROOM: &str = "!read:localhost";
const USER: &str = "@fixture:localhost";
const EVENT: &str = "$read-event";
const DETAIL: &str = "private-server-detail";

#[derive(Clone, Copy)]
enum Response {
    Http(u16, &'static str),
    Disconnect,
}

struct State {
    response: Response,
    refresh: Option<Response>,
    writes: Vec<(String, Value)>,
    refreshes: usize,
}

struct Server {
    origin: String,
    state: Arc<StdMutex<State>>,
    stop: Arc<AtomicBool>,
    worker: Option<std::thread::JoinHandle<()>>,
}

impl Server {
    fn new(response: Response, refresh: Option<Response>) -> Self {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        listener.set_nonblocking(true).unwrap();
        let origin = format!("http://{}", listener.local_addr().unwrap());
        let stop = Arc::new(AtomicBool::new(false));
        let state = Arc::new(StdMutex::new(State {
            response,
            refresh,
            writes: vec![],
            refreshes: 0,
        }));
        let stopping = stop.clone();
        let shared = state.clone();
        let worker = std::thread::spawn(move || {
            while !stopping.load(Ordering::SeqCst) {
                let (mut socket, _) = match listener.accept() {
                    Ok(value) => value,
                    Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => {
                        std::thread::sleep(Duration::from_millis(2));
                        continue;
                    }
                    Err(error) => panic!("read fixture accept failed: {error}"),
                };
                socket.set_nonblocking(false).unwrap();
                let request = super::tests::receive_http_request(&mut socket);
                let text = String::from_utf8_lossy(&request);
                let mut route = text.lines().next().unwrap().split_whitespace();
                let method = route.next().unwrap();
                let path = route.next().unwrap().split('?').next().unwrap();
                let mut state = shared.lock().unwrap();
                let response = if path.ends_with("/sync") {
                    Some((200, sync_response().to_string()))
                } else if path.ends_with("/keys/upload") {
                    Some((
                        200,
                        r#"{"one_time_key_counts":{"signed_curve25519":50}}"#.into(),
                    ))
                } else if path.ends_with("/keys/query") {
                    Some((200, r#"{"device_keys":{},"failures":{}}"#.into()))
                } else if path.ends_with("/refresh") {
                    state.refreshes += 1;
                    response_body(state.refresh.expect("unexpected refresh"))
                } else if (method == "POST"
                    && (path.ends_with("/read_markers") || path.contains("/receipt/")))
                    || (method == "PUT" && path.ends_with("/account_data/m.marked_unread"))
                {
                    let body = text.split_once("\r\n\r\n").unwrap().1;
                    state
                        .writes
                        .push((path.into(), serde_json::from_str(body).unwrap()));
                    response_body(state.response)
                } else {
                    Some((404, r#"{"errcode":"M_NOT_FOUND"}"#.into()))
                };
                drop(state);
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
            state,
            stop,
            worker: Some(worker),
        }
    }

    async fn session(&self) -> ChatSession {
        let client = Client::builder()
            .homeserver_url(&self.origin)
            .server_versions([MatrixVersion::V1_15])
            .handle_refresh_tokens()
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
        let refresh_token = self
            .state
            .lock()
            .unwrap()
            .refresh
            .map(|_| "synthetic-refresh".into());
        client
            .restore_session(MatrixSession {
                meta: matrix_sdk::SessionMeta {
                    user_id: USER.try_into().unwrap(),
                    device_id: "FIXTURE".into(),
                },
                tokens: SessionTokens {
                    access_token: "synthetic-access".into(),
                    refresh_token,
                },
            })
            .await
            .unwrap();
        // The cache must be subscribed before sync so room receipts really hit
        // the wire instead of being filtered as unknown/old event positions.
        let session = ChatSession::from_client(client).await.unwrap();
        session
            .client
            .sync_once(SyncSettings::default().timeout(Duration::from_millis(1)))
            .await
            .unwrap();
        let (cache, _guard) = session
            .client
            .event_cache()
            .room(ROOM.try_into().unwrap())
            .await
            .unwrap();
        tokio::time::timeout(Duration::from_secs(2), async {
            while cache
                .find_event(event_id!("$read-event"))
                .await
                .unwrap()
                .is_none()
            {
                tokio::task::yield_now().await;
            }
        })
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

fn response_body(response: Response) -> Option<(u16, String)> {
    match response {
        Response::Http(status, body) => Some((status, body.into())),
        Response::Disconnect => None,
    }
}

fn sync_response() -> Value {
    json!({
        "next_batch":"s1", "rooms":{"join":{ROOM:{
            "state":{"events":[
                {"type":"m.room.create","state_key":"","sender":USER,"event_id":"$create","origin_server_ts":1,"content":{"creator":USER,"room_version":"10"}},
                {"type":"m.room.member","state_key":USER,"sender":USER,"event_id":"$join","origin_server_ts":2,"content":{"membership":"join"}}
            ]},
            "timeline":{"limited":false,"events":[
                {"type":"m.room.message","sender":"@other:localhost","event_id":EVENT,"origin_server_ts":3,"content":{"msgtype":"m.text","body":"fixture"}}
            ]},
            "ephemeral":{"events":[]}, "account_data":{"events":[]}
        }}}
    })
}

#[derive(Clone, Copy, Debug)]
enum Operation {
    Room,
    Thread,
    Unread,
}

impl Operation {
    async fn run(self, session: &ChatSession) -> Result<(), CoreError> {
        match self {
            Self::Room => session
                .advance_read_state(ROOM.into(), EVENT.into(), Some(EVENT.into()), false)
                .await
                .map(|_| ()),
            Self::Thread => {
                session
                    .mark_thread_read(ROOM.into(), "$root".into(), EVENT.into(), false)
                    .await
            }
            Self::Unread => session.set_room_unread(ROOM.into(), true).await.map(|_| ()),
        }
    }

    fn assert_request(self, state: &State) {
        assert_eq!(
            state.writes.len(),
            1,
            "{self:?} must reach its write endpoint once"
        );
        let (path, body) = &state.writes[0];
        match self {
            Self::Room => {
                assert!(path.ends_with("/read_markers"));
                assert!(body.get("m.read.private").is_none());
                assert_eq!(body["m.fully_read"], EVENT);
            }
            Self::Thread => {
                assert!(path.contains("/receipt/m.read.private/"));
                assert_eq!(body["thread_id"], "$root");
            }
            Self::Unread => {
                assert!(path.ends_with("/account_data/m.marked_unread"));
                assert_eq!(body["unread"], true);
            }
        }
    }
}

fn assert_error(error: CoreError, kind: CoreErrorKind, retryable: bool) {
    assert_eq!(error.kind, kind, "{error}");
    assert_eq!(error.retryable, retryable);
    for private in [DETAIL, "synthetic-access", "synthetic-refresh", ROOM, USER] {
        assert!(!error.message.contains(private));
    }
    if !retryable {
        assert!(!error.message.contains("will be retried"));
    }
}

#[tokio::test]
async fn read_writes_classify_real_http_failures_and_preserve_receipt_scope() {
    for (status, body, kind, retryable) in [
        (
            401,
            r#"{"errcode":"M_UNKNOWN_TOKEN","error":"private-server-detail"}"#,
            CoreErrorKind::SessionExpired,
            false,
        ),
        (
            403,
            r#"{"errcode":"M_FORBIDDEN","error":"private-server-detail"}"#,
            CoreErrorKind::RoomUnavailable,
            false,
        ),
        (
            404,
            r#"{"errcode":"M_UNRECOGNIZED","error":"private-server-detail"}"#,
            CoreErrorKind::RoomUnavailable,
            false,
        ),
        (
            400,
            r#"{"errcode":"M_INVALID_PARAM","error":"private-server-detail"}"#,
            CoreErrorKind::InvalidInput,
            false,
        ),
        (
            429,
            r#"{"errcode":"M_LIMIT_EXCEEDED","error":"private-server-detail"}"#,
            CoreErrorKind::Network,
            true,
        ),
        (
            503,
            r#"{"errcode":"M_UNKNOWN_TOKEN","error":"private-server-detail"}"#,
            CoreErrorKind::Network,
            true,
        ),
        (
            503,
            "private-server-detail: unavailable",
            CoreErrorKind::Network,
            true,
        ),
        (
            400,
            "private-server-detail: invalid JSON",
            CoreErrorKind::Network,
            false,
        ),
    ] {
        for operation in [Operation::Room, Operation::Thread, Operation::Unread] {
            let server = Server::new(Response::Http(status, body), None);
            let session = server.session().await;
            let error = operation
                .run(&session)
                .await
                .expect_err(&format!("{operation:?} status {status} must fail"));
            assert_error(error, kind.clone(), retryable);
            operation.assert_request(&server.state.lock().unwrap());
            session.shutdown().await;
        }
    }
}

#[tokio::test]
async fn a_thread_receipt_on_its_root_is_refused_without_a_request() {
    let server = Server::new(Response::Http(200, "{}"), None);
    let session = server.session().await;
    let error = session
        .mark_thread_read(ROOM.into(), EVENT.into(), EVENT.into(), false)
        .await
        .unwrap_err();
    assert_error(error, CoreErrorKind::InvalidInput, false);
    assert!(server.state.lock().unwrap().writes.is_empty());
    session.shutdown().await;
}

#[tokio::test]
async fn read_retry_after_disconnect_or_permanent_rejection_can_succeed() {
    for response in [
        Response::Disconnect,
        Response::Http(403, r#"{"errcode":"M_FORBIDDEN"}"#),
    ] {
        for operation in [Operation::Room, Operation::Thread, Operation::Unread] {
            let server = Server::new(response, None);
            let session = server.session().await;
            let error = operation.run(&session).await.unwrap_err();
            assert_eq!(error.retryable, matches!(response, Response::Disconnect));
            operation.assert_request(&server.state.lock().unwrap());
            server.state.lock().unwrap().response = Response::Http(200, "{}");
            operation.run(&session).await.unwrap();
            {
                let state = server.state.lock().unwrap();
                if matches!(operation, Operation::Room) {
                    assert_eq!(state.writes.len(), 3);
                    assert!(state.writes[2].0.contains("/receipt/m.read.private/"));
                    assert_eq!(state.writes[2].1["thread_id"], "main");
                } else {
                    assert_eq!(state.writes.len(), 2);
                }
            }
            session.shutdown().await;
        }
    }
}

#[tokio::test]
async fn main_public_and_private_receipts_do_not_acknowledge_threads() {
    let server = Server::new(Response::Http(200, "{}"), None);
    let session = server.session().await;
    session
        .advance_read_state(ROOM.into(), EVENT.into(), None, true)
        .await
        .unwrap();
    {
        let state = server.state.lock().unwrap();
        assert_eq!(state.writes.len(), 3);
        assert_eq!(state.writes[0].1, json!({"m.fully_read": "$create"}));
        for (index, receipt_type) in [(1, "m.read.private"), (2, "m.read")] {
            assert!(
                state.writes[index]
                    .0
                    .contains(&format!("/receipt/{receipt_type}/"))
            );
            assert_eq!(state.writes[index].1, json!({"thread_id": "main"}));
        }
    }
    session.shutdown().await;
}

#[tokio::test]
async fn read_refresh_rejections_are_distinct_from_transient_refresh_failures() {
    for (refresh, kind, retryable) in [
        (
            Response::Http(
                401,
                r#"{"errcode":"M_UNKNOWN_TOKEN","error":"private-server-detail"}"#,
            ),
            CoreErrorKind::SessionExpired,
            false,
        ),
        (
            Response::Http(403, r#"{"errcode":"M_FORBIDDEN"}"#),
            CoreErrorKind::Network,
            true,
        ),
        (
            Response::Http(
                503,
                r#"{"errcode":"M_UNKNOWN_TOKEN","error":"private-server-detail"}"#,
            ),
            CoreErrorKind::Network,
            true,
        ),
        (Response::Disconnect, CoreErrorKind::Network, true),
    ] {
        let server = Server::new(
            Response::Http(
                401,
                r#"{"errcode":"M_UNKNOWN_TOKEN","error":"private-server-detail"}"#,
            ),
            Some(refresh),
        );
        let session = server.session().await;
        let error = Operation::Unread.run(&session).await.unwrap_err();
        {
            let state = server.state.lock().unwrap();
            Operation::Unread.assert_request(&state);
            assert_eq!(state.refreshes, 1);
        }
        assert_error(error, kind, retryable);
        session.shutdown().await;
    }
}

#[tokio::test]
async fn read_cached_errors_retain_classification() {
    let server = Server::new(Response::Http(403, r#"{"errcode":"M_FORBIDDEN"}"#), None);
    let session = server.session().await;
    let error = session
        .room(ROOM)
        .unwrap()
        .send_single_receipt(
            matrix_sdk::ruma::api::client::receipt::create_receipt::v3::ReceiptType::ReadPrivate,
            ReceiptThread::Unthreaded,
            event_id!("$read-event").into(),
        )
        .await
        .unwrap_err();
    let Error::Http(error) = error else {
        panic!("Expected HTTP failure")
    };
    let error = Error::Http(Box::new(HttpError::Cached(Arc::new(*error))));
    assert_error(
        read_state_error(&error),
        CoreErrorKind::RoomUnavailable,
        false,
    );
    session.shutdown().await;
}

#[test]
fn read_local_and_refresh_failures_preserve_retries_except_definite_rejections() {
    use matrix_sdk::authentication::oauth::error::{
        BasicErrorResponse, BasicErrorResponseType, HttpClientError, OAuthError, RequestTokenError,
    };
    assert_error(
        read_state_error(&Error::Timeout),
        CoreErrorKind::Network,
        true,
    );
    for error in [
        Error::SerdeJson(serde_json::from_str::<Value>("[").unwrap_err()),
        Error::StateStore(Box::new(matrix_sdk::StoreError::Json(
            serde_json::from_str::<Value>("[").unwrap_err(),
        ))),
    ] {
        assert_error(read_state_error(&error), CoreErrorKind::Storage, false);
        assert_error(
            read_timeline_error(matrix_sdk_ui::timeline::Error::Sdk(error)),
            CoreErrorKind::Storage,
            false,
        );
    }
    assert_error(
        read_state_error(&Error::Io(std::io::Error::from(
            std::io::ErrorKind::PermissionDenied,
        ))),
        CoreErrorKind::Storage,
        true,
    );
    assert_error(
        read_timeline_error(matrix_sdk_ui::timeline::Error::Sdk(Error::Timeout)),
        CoreErrorKind::Network,
        true,
    );
    assert_error(
        read_timeline_error(matrix_sdk_ui::timeline::Error::EventCacheError(
            matrix_sdk::event_cache::EventCacheError::NotSubscribedYet,
        )),
        CoreErrorKind::Storage,
        true,
    );
    let server_error = |kind| {
        OAuthError::RefreshToken(RequestTokenError::ServerResponse(BasicErrorResponse::new(
            kind, None, None,
        )))
    };
    for (oauth, kind, retryable) in [
        (
            server_error(BasicErrorResponseType::InvalidGrant),
            CoreErrorKind::SessionExpired,
            false,
        ),
        (
            server_error(BasicErrorResponseType::InvalidClient),
            CoreErrorKind::Network,
            true,
        ),
        (
            server_error(BasicErrorResponseType::Extension(
                "temporarily_unavailable".into(),
            )),
            CoreErrorKind::Network,
            true,
        ),
        (
            OAuthError::RefreshToken(RequestTokenError::Request(HttpClientError::Io(
                std::io::Error::from(std::io::ErrorKind::ConnectionRefused),
            ))),
            CoreErrorKind::Network,
            true,
        ),
    ] {
        let error = Error::Http(Box::new(HttpError::Cached(Arc::new(
            HttpError::RefreshToken(RefreshTokenError::OAuth(Arc::new(oauth))),
        ))));
        assert_error(read_state_error(&error), kind, retryable);
    }
}
