//! Exercise gallery pagination and direct downloads through the real SDK.
use super::*;
use matrix_sdk::{
    authentication::{SessionTokens, matrix::MatrixSession},
    config::RequestConfig,
    ruma::{
        UserId,
        api::{MatrixVersion, client::room::create_room},
    },
};
use serde_json::{Value, json};
use std::{
    collections::HashMap,
    io::Write,
    net::{TcpListener, TcpStream},
    sync::{
        Mutex as StdMutex,
        atomic::{AtomicBool, Ordering},
    },
};

const ROOM: &str = "!gallery:localhost";
const SENDER: &str = "@fixture:localhost";

#[derive(Clone, Copy)]
enum Relations {
    Empty,
    Oversized,
    EmptyCursor,
    LongCursor,
    RepeatedCursor,
    RevisionCap,
    Edited,
    Unavailable,
    Disconnected,
    Expired,
}

struct ServerState {
    history: Vec<Value>,
    older: Vec<Value>,
    next_batch: Option<&'static str>,
    relations: HashMap<String, Relations>,
    history_failure: Option<u16>,
    history_requests: Vec<Option<String>>,
    relation_requests: HashMap<String, usize>,
    downloads: Vec<String>,
}

struct Fixture {
    origin: String,
    state: Arc<StdMutex<ServerState>>,
    stop: Arc<AtomicBool>,
    worker: Option<std::thread::JoinHandle<()>>,
}

impl Fixture {
    fn new(ids: &[&str], relations: &[(&str, Relations)]) -> Self {
        let state = Arc::new(StdMutex::new(ServerState {
            history: ids.iter().map(|id| original(id)).collect(),
            older: vec![original("$older")],
            next_batch: Some("older-page"),
            relations: relations
                .iter()
                .map(|(id, mode)| ((*id).to_owned(), *mode))
                .collect(),
            history_failure: None,
            history_requests: Vec::new(),
            relation_requests: HashMap::new(),
            downloads: Vec::new(),
        }));
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        listener.set_nonblocking(true).unwrap();
        let origin = format!("http://{}", listener.local_addr().unwrap());
        let stop = Arc::new(AtomicBool::new(false));
        let stopping = stop.clone();
        let serving = state.clone();
        let worker = std::thread::spawn(move || {
            while !stopping.load(Ordering::SeqCst) {
                let (mut socket, _) = match listener.accept() {
                    Ok(value) => value,
                    Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => {
                        std::thread::sleep(Duration::from_millis(2));
                        continue;
                    }
                    Err(error) => panic!("Gallery fixture accept failed: {error}"),
                };
                socket.set_nonblocking(false).unwrap();
                socket
                    .set_read_timeout(Some(Duration::from_secs(2)))
                    .unwrap();
                socket
                    .set_write_timeout(Some(Duration::from_secs(2)))
                    .unwrap();
                let Some(target) = request_target(&mut socket) else {
                    continue;
                };
                let url = url::Url::parse(&format!("http://fixture{target}")).unwrap();
                let path = url.path();
                let from = url
                    .query_pairs()
                    .find_map(|(key, value)| (key == "from").then(|| value.into_owned()));
                let response = serving.lock().unwrap().response(path, from);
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
        let homeserver = url::Url::parse(&self.origin).unwrap();
        let client = Client::builder()
            .homeserver_url(homeserver.clone())
            .server_versions([MatrixVersion::V1_15])
            .media_fetcher(BoundedMediaFetcher::new(&homeserver, None).unwrap())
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
            .restore_session(MatrixSession {
                meta: matrix_sdk::SessionMeta {
                    user_id: UserId::parse(SENDER).unwrap(),
                    device_id: "GALLERY".into(),
                },
                tokens: SessionTokens {
                    access_token: "synthetic-gallery-token".to_owned(),
                    refresh_token: None,
                },
            })
            .await
            .unwrap();
        client
            .create_room(create_room::v3::Request::new())
            .await
            .unwrap();
        ChatSession::from_client(client).await.unwrap()
    }
}

impl Drop for Fixture {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::SeqCst);
        if let Some(worker) = self.worker.take() {
            let result = worker.join();
            if !std::thread::panicking() {
                result.expect("gallery fixture worker failed");
            }
        }
    }
}

impl ServerState {
    fn response(&mut self, path: &str, from: Option<String>) -> Option<(u16, String)> {
        if path.ends_with("/createRoom") {
            return Some((200, json!({"room_id": ROOM}).to_string()));
        }
        if path.ends_with("/messages") {
            self.history_requests.push(from.clone());
            if let Some(status) = self.history_failure {
                return Some((
                    status,
                    json!({"errcode":"M_UNKNOWN", "error":"fixture history failure"}).to_string(),
                ));
            }
            let older = from.as_deref() == Some("older-page");
            return Some((
                200,
                json!({
                    "start": from.as_deref().unwrap_or("initial-page"),
                    "end": if older { None } else { self.next_batch },
                    "chunk": if older { &self.older } else { &self.history },
                    "state": [],
                })
                .to_string(),
            ));
        }
        if let Some((_, suffix)) = path.split_once("/relations/") {
            let id = suffix.split('/').next().unwrap().replace("%24", "$");
            let count = self.relation_requests.entry(id.clone()).or_default();
            *count += 1;
            let count = *count;
            let (chunk, next) = match self.relations.get(&id).copied().unwrap_or(Relations::Empty) {
                Relations::Empty => (vec![], None),
                Relations::Oversized => (
                    (0..65)
                        .map(|index| edit(&id, &format!("$edit-{index}"), SENDER, "unchecked"))
                        .collect(),
                    None,
                ),
                Relations::EmptyCursor => (vec![], Some(String::new())),
                Relations::LongCursor => (vec![], Some("x".repeat(4097))),
                Relations::RepeatedCursor => (vec![], Some("repeated".to_owned())),
                Relations::RevisionCap => (
                    vec![edit(
                        &id,
                        &format!("$invalid-{count}"),
                        "@other:localhost",
                        "invalid",
                    )],
                    Some(format!("revision-{count}")),
                ),
                Relations::Edited => (
                    vec![
                        edit(&id, "$wrong-sender", "@other:localhost", "invalid"),
                        edit(&id, "$latest", SENDER, "latest"),
                        edit(&id, "$older-edit", SENDER, "older"),
                    ],
                    None,
                ),
                Relations::Unavailable => {
                    return Some((
                        503,
                        r#"{"errcode":"M_UNKNOWN","error":"fixture relations unavailable"}"#
                            .to_owned(),
                    ));
                }
                Relations::Disconnected => return None,
                Relations::Expired => {
                    return Some((
                        401,
                        r#"{"errcode":"M_UNKNOWN_TOKEN","error":"fixture token expired"}"#
                            .to_owned(),
                    ));
                }
            };
            return Some((200, json!({"chunk":chunk,"next_batch":next}).to_string()));
        }
        if let Some((_, id)) = path.split_once("/event/") {
            return Some((200, original(&id.replace("%24", "$")).to_string()));
        }
        if let Some((_, media)) = path.split_once("/media/download/") {
            self.downloads.push(media.to_owned());
            return Some((200, "validated latest media".to_owned()));
        }
        Some((
            404,
            r#"{"errcode":"M_NOT_FOUND","error":"fixture metadata absent"}"#.to_owned(),
        ))
    }
}

fn request_target(socket: &mut TcpStream) -> Option<String> {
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
            return headers
                .lines()
                .next()?
                .split_whitespace()
                .nth(1)
                .map(str::to_owned);
        }
    }
    None
}

fn file_content(name: &str) -> Value {
    json!({"msgtype":"m.file", "body":format!("{name}.bin"), "url":format!("mxc://localhost/{name}"), "info":{"mimetype":"application/octet-stream","size":22}})
}

fn original(id: &str) -> Value {
    json!({"type":"m.room.message","event_id":id,"room_id":ROOM,"sender":SENDER,"origin_server_ts":1,"content":file_content(&format!("original-{}",id.trim_start_matches('$')))})
}

fn edit(original: &str, id: &str, sender: &str, name: &str) -> Value {
    let mut content = file_content(name);
    content["m.new_content"] = file_content(name);
    content["m.relates_to"] = json!({"rel_type":"m.replace","event_id":original});
    json!({"type":"m.room.message","event_id":id,"room_id":ROOM,"sender":sender,"origin_server_ts":2,"content":content})
}

async fn page(session: &ChatSession, from: &str) -> Result<RoomMediaPage, CoreError> {
    tokio::time::timeout(
        Duration::from_secs(5),
        session.room_media(ROOM.to_owned(), Some(from.to_owned())),
    )
    .await
    .expect("gallery page exceeded the fixture deadline")
}

async fn download(
    session: &ChatSession,
    id: &str,
    revision: Option<String>,
) -> Result<Vec<u8>, CoreError> {
    tokio::time::timeout(
        Duration::from_secs(5),
        session.download_attachment_at_revision(ROOM.to_owned(), id.to_owned(), revision),
    )
    .await
    .expect("gallery download exceeded the fixture deadline")
}

#[tokio::test]
async fn permanent_revision_failures_skip_only_the_bad_gallery_candidate() {
    for (failure, calls) in [
        (Relations::Oversized, 1),
        (Relations::EmptyCursor, 1),
        (Relations::LongCursor, 1),
        (Relations::RepeatedCursor, 2),
        (Relations::RevisionCap, 8),
    ] {
        let fixture = Fixture::new(&["$bad", "$good"], &[("$bad", failure)]);
        let session = fixture.session().await;
        let page = page(&session, "initial-page").await.unwrap();
        assert_eq!(page.items.len(), 1);
        assert_eq!(page.items[0].event_id, "$good");
        assert_eq!(page.skipped_items, 1);
        assert_eq!(page.missing_keys, 0);
        assert_eq!(page.scanned, 2);
        assert_eq!(page.next_batch.as_deref(), Some("older-page"));
        assert_eq!(
            fixture.state.lock().unwrap().relation_requests["$bad"],
            calls
        );

        // The direct-download path retains its safety error. It cannot serve
        // the original file merely because the gallery skipped the candidate.
        let error = download(&session, "$bad", None).await.unwrap_err();
        assert_eq!(error.kind, CoreErrorKind::InvalidInput);
        assert!(!error.retryable);
        assert!(fixture.state.lock().unwrap().downloads.is_empty());
        session.shutdown().await;
    }
}

#[tokio::test]
async fn an_all_skipped_gallery_page_keeps_its_older_history_cursor() {
    let fixture = Fixture::new(
        &["$bad", "$also-bad"],
        &[
            ("$bad", Relations::RepeatedCursor),
            ("$also-bad", Relations::RevisionCap),
        ],
    );
    let session = fixture.session().await;
    let first = page(&session, "initial-page").await.unwrap();
    assert!(first.items.is_empty());
    assert_eq!(first.skipped_items, 2);
    assert_eq!(first.scanned, 2);
    let second = page(&session, first.next_batch.as_deref().unwrap())
        .await
        .unwrap();
    assert_eq!(second.items.len(), 1);
    assert_eq!(second.items[0].event_id, "$older");
    assert_eq!(second.skipped_items, 0);
    assert_eq!(second.scanned, 1);
    assert!(second.next_batch.is_none());
    session.shutdown().await;
}

#[tokio::test]
async fn revision_transport_and_session_errors_fail_then_retry_the_same_page() {
    for failure in [
        Relations::Unavailable,
        Relations::Disconnected,
        Relations::Expired,
    ] {
        let fixture = Fixture::new(&["$good", "$bad"], &[("$bad", failure)]);
        let session = fixture.session().await;
        let error = page(&session, "retry-this-page").await.unwrap_err();
        assert_eq!(error.kind, CoreErrorKind::Network);
        assert!(error.retryable);
        fixture
            .state
            .lock()
            .unwrap()
            .relations
            .insert("$bad".to_owned(), Relations::Empty);
        let retried = page(&session, "retry-this-page").await.unwrap();
        assert_eq!(
            retried
                .items
                .iter()
                .map(|item| item.event_id.as_str())
                .collect::<Vec<_>>(),
            ["$good", "$bad"]
        );
        assert_eq!(retried.skipped_items, 0);
        assert_eq!(
            fixture.state.lock().unwrap().history_requests,
            [
                Some("retry-this-page".to_owned()),
                Some("retry-this-page".to_owned())
            ]
        );
        session.shutdown().await;
    }
}

#[tokio::test]
async fn gallery_page_level_failures_are_not_converted_into_item_skips() {
    let fixture = Fixture::new(&["$bad"], &[("$bad", Relations::Oversized)]);
    let session = fixture.session().await;
    fixture.state.lock().unwrap().history_failure = Some(503);
    let unavailable = page(&session, "initial-page").await.unwrap_err();
    assert_eq!(unavailable.kind, CoreErrorKind::Network);
    assert!(unavailable.retryable);
    {
        let mut state = fixture.state.lock().unwrap();
        state.history_failure = None;
        state.history = (0..101)
            .map(|index| original(&format!("$item-{index}")))
            .collect();
    }
    let oversized = page(&session, "initial-page").await.unwrap_err();
    assert_eq!(oversized.kind, CoreErrorKind::InvalidInput);
    assert!(!oversized.retryable);
    assert!(fixture.state.lock().unwrap().relation_requests.is_empty());
    session.shutdown().await;
}

#[tokio::test]
async fn latest_validated_edit_wins_and_a_later_failure_never_serves_the_original() {
    let fixture = Fixture::new(
        &["$bad", "$good"],
        &[("$bad", Relations::Oversized), ("$good", Relations::Edited)],
    );
    let session = fixture.session().await;
    let page = page(&session, "initial-page").await.unwrap();
    assert_eq!(page.skipped_items, 1);
    assert_eq!(page.items.len(), 1);
    assert_eq!(page.items[0].attachment.name, "latest.bin");
    let revision = page.items[0].attachment.content_revision.clone();
    assert_eq!(
        download(&session, "$good", Some(revision.clone()))
            .await
            .unwrap(),
        b"validated latest media"
    );
    fixture
        .state
        .lock()
        .unwrap()
        .relations
        .insert("$good".to_owned(), Relations::RepeatedCursor);
    let error = download(&session, "$good", Some(revision))
        .await
        .unwrap_err();
    assert_eq!(error.kind, CoreErrorKind::InvalidInput);
    assert_eq!(
        fixture.state.lock().unwrap().downloads,
        ["localhost/latest"]
    );
    session.shutdown().await;
}
