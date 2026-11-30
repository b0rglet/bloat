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
const FILTER_IDS: [&str; 10] = [
    "$first",
    "$edited",
    "$third",
    "$fourth",
    "$fifth",
    "$sixth",
    "$seventh",
    "$eighth",
    "$ninth",
    "$boundary",
];

#[derive(Clone, Copy)]
enum Relations {
    Empty,
    Oversized,
    EmptyCursor,
    LongCursor,
    RepeatedCursor,
    RevisionCap,
    Edited,
    EditedOutOfOrder,
    EditedTimestampTie,
    EditedWithThread,
    Unavailable,
    Disconnected,
    Expired,
}

#[derive(Clone, Copy, Debug)]
enum EditFilter {
    Supported,
    Ignored,
    Rejected,
    Unavailable,
    EmptyThenEdited,
    RepeatedCursor,
    TooManyPages,
    Oversized,
    MalformedId,
    PartialMirror,
    MalformedMirror,
    SlowRequests,
    ForeignRoom,
    DuplicateAcrossPages,
    MissingChunk,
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
    edit_filter: Option<EditFilter>,
    mirror_requests: Vec<(Option<String>, String)>,
    filtered_requests: Vec<(Option<String>, String)>,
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
            edit_filter: None,
            mirror_requests: Vec::new(),
            filtered_requests: Vec::new(),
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
                let response = serving.lock().unwrap().response(&url);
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
        let mut builder = Client::builder()
            .homeserver_url(homeserver.clone())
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
            );
        // Existing fixtures deliberately have no advertised filter feature.
        // Optimized fixtures exercise real SDK version discovery and caching.
        if self.state.lock().unwrap().edit_filter.is_none() {
            builder = builder.server_versions([MatrixVersion::V1_15]);
        }
        let client = builder.build().await.unwrap();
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
    fn response(&mut self, url: &url::Url) -> Option<(u16, String)> {
        let path = url.path();
        let query: HashMap<_, _> = url.query_pairs().into_owned().collect();
        let from = query.get("from").cloned();
        if path.ends_with("/versions") {
            return Some((
                200,
                json!({
                    "versions": ["v1.15"],
                    "unstable_features": {"org.matrix.msc3440.stable": self.edit_filter.is_some()},
                })
                .to_string(),
            ));
        }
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
            if let (Some(mode), Some(to)) = (self.edit_filter, query.get("to")) {
                if matches!(mode, EditFilter::SlowRequests) {
                    // Each request fits the client's normal two-second HTTP
                    // timeout; the pair exceeds the optional scan's budget.
                    std::thread::sleep(Duration::from_millis(1200));
                }
                let filter: Value = serde_json::from_str(query.get("filter").unwrap()).unwrap();
                let filtered = filter.get("related_by_rel_types").is_some();
                if filtered {
                    self.filtered_requests.push((from.clone(), to.clone()));
                    if matches!(mode, EditFilter::MissingChunk) {
                        return Some((200, json!({"start": from}).to_string()));
                    }
                } else {
                    self.mirror_requests.push((from.clone(), to.clone()));
                }
                // Model an exclusive `to` boundary equal to the last event's
                // cursor, as in Tuwunel. That event must remain unchecked.
                let mut chunk: Vec<_> = self
                    .history
                    .iter()
                    .take(self.history.len().saturating_sub(1))
                    .cloned()
                    .collect();
                let mut end = None;
                if filtered {
                    if matches!(mode, EditFilter::Rejected | EditFilter::Unavailable) {
                        return Some((
                            if matches!(mode, EditFilter::Rejected) {400} else {503},
                            json!({"errcode":"M_UNRECOGNIZED","error":"fixture filter unavailable"}).to_string(),
                        ));
                    }
                    if !matches!(mode, EditFilter::Ignored) {
                        chunk.retain(|event| {
                            self.relations
                                .get(event["event_id"].as_str().unwrap())
                                .is_some_and(|mode| !matches!(mode, Relations::Empty))
                        });
                    }
                    match mode {
                        EditFilter::EmptyThenEdited if self.filtered_requests.len() == 1 => {
                            chunk.clear();
                            end = Some("filtered-next".to_owned());
                        }
                        EditFilter::RepeatedCursor => {
                            chunk.clear();
                            end = Some("filtered-repeat".to_owned());
                        }
                        EditFilter::TooManyPages => {
                            chunk.clear();
                            end = Some(format!("filtered-{}", self.filtered_requests.len()));
                        }
                        EditFilter::Oversized => {
                            chunk = (0..101)
                                .map(|index| original(&format!("$extra-{index}")))
                                .collect()
                        }
                        EditFilter::MalformedId => chunk = vec![json!({"event_id": 42})],
                        EditFilter::ForeignRoom => {
                            for event in &mut chunk {
                                event["room_id"] = json!("!another-room:localhost");
                            }
                        }
                        EditFilter::DuplicateAcrossPages if self.filtered_requests.len() == 1 => {
                            end = Some("filtered-next".to_owned());
                        }
                        _ => {}
                    }
                } else {
                    match mode {
                        EditFilter::PartialMirror => {
                            chunk.truncate(1);
                            end = Some("mirror-more".to_owned());
                        }
                        EditFilter::MalformedMirror => {
                            chunk = vec![json!({"type":"m.room.message"})]
                        }
                        _ => {}
                    }
                }
                return Some((
                    200,
                    json!({
                        "start": from.as_deref().unwrap_or("response-start-not-reusable"),
                        "end": end,
                        "chunk": chunk,
                        "state": [],
                    })
                    .to_string(),
                ));
            }
            // Return only the requested event types, as a server does.
            let types: Option<Vec<String>> = query
                .get("filter")
                .and_then(|filter| serde_json::from_str::<Value>(filter).ok())
                .and_then(|filter| serde_json::from_value(filter.get("types")?.clone()).ok());
            let chunk: Vec<&Value> = if older { &self.older } else { &self.history }
                .iter()
                .filter(|event| {
                    types
                        .as_ref()
                        .is_none_or(|types| types.iter().any(|kind| event["type"] == *kind))
                })
                .collect();
            return Some((
                200,
                json!({
                    "start": "response-start-not-reusable",
                    "end": if older { None } else { self.next_batch },
                    "chunk": chunk,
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
                Relations::Edited
                | Relations::EditedWithThread
                | Relations::EditedOutOfOrder
                | Relations::EditedTimestampTie => {
                    let mut latest = edit(&id, "$latest", SENDER, "latest");
                    latest["origin_server_ts"] = json!(3);
                    if matches!(self.relations.get(&id), Some(Relations::EditedTimestampTie)) {
                        latest["origin_server_ts"] = json!(2);
                    }
                    if matches!(self.relations.get(&id), Some(Relations::EditedWithThread)) {
                        latest["content"]["m.new_content"]["m.relates_to"] =
                            thread_relation("$replacement-thread");
                    }
                    let mut edits = vec![
                        edit(&id, "$wrong-sender", "@other:localhost", "invalid"),
                        latest,
                        edit(&id, "$older-edit", SENDER, "older"),
                    ];
                    if matches!(self.relations.get(&id), Some(Relations::EditedOutOfOrder)) {
                        edits.reverse();
                    }
                    (edits, None)
                }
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
            let id = id.replace("%24", "$");
            let event = self
                .history
                .iter()
                .find(|event| event["event_id"] == id)
                .cloned()
                .unwrap_or_else(|| original(&id));
            return Some((200, event.to_string()));
        }
        if let Some((_, media)) = path.split_once("/media/download/") {
            self.downloads.push(media.to_owned());
            if media == "localhost/oversized-thumbnail" {
                // Just over the 1 MiB preview limit.
                return Some((200, "x".repeat(1024 * 1024 + 1)));
            }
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

fn thread_relation(root: &str) -> Value {
    json!({"rel_type":"m.thread", "event_id":root, "m.in_reply_to":{"event_id":"$previous-reply"}, "is_falling_back":true})
}

fn text_original(id: &str) -> Value {
    let mut event = original(id);
    event["content"] = json!({"msgtype":"m.text", "body":"Original fixture text"});
    event
}

fn filtered_fixture(mode: EditFilter) -> Fixture {
    let fixture = Fixture::new(&FILTER_IDS, &[("$edited", Relations::Edited)]);
    fixture.state.lock().unwrap().edit_filter = Some(mode);
    fixture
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
async fn gallery_replacements_use_timestamp_and_event_id_not_relations_order() {
    for (relations, expected) in [
        (Relations::EditedOutOfOrder, "latest.bin"),
        (Relations::EditedTimestampTie, "older.bin"),
    ] {
        let fixture = Fixture::new(&["$item"], &[("$item", relations)]);
        let session = fixture.session().await;
        let result = page(&session, "initial-page").await.unwrap();
        assert_eq!(result.items.len(), 1);
        assert_eq!(result.items[0].attachment.name, expected);
        session.shutdown().await;
    }
}

#[tokio::test]
async fn gallery_thread_identity_comes_from_original_messages() {
    let fixture = Fixture::new(
        &[
            "$thread-file",
            "$edited-thread-file",
            "$room-file",
            "$reply-file",
        ],
        &[("$edited-thread-file", Relations::Edited)],
    );
    {
        let mut state = fixture.state.lock().unwrap();
        state.history[0]["content"]["m.relates_to"] = thread_relation("$first-thread");
        state.history[1]["content"]["m.relates_to"] = thread_relation("$second-thread");
        state.history[1]["content"]["m.relates_to"]["is_falling_back"] = json!(false);
        state.history[3]["content"]["m.relates_to"] =
            json!({"m.in_reply_to":{"event_id":"$ordinary-reply-target"}});
    }
    let session = fixture.session().await;
    let result = page(&session, "initial-page").await.unwrap();
    assert_eq!(result.items.len(), 4);
    assert_eq!(
        result.items[0].thread_root.as_deref(),
        Some("$first-thread")
    );
    assert_eq!(
        result.items[1].thread_root.as_deref(),
        Some("$second-thread")
    );
    assert_eq!(result.items[1].attachment.name, "latest.bin");
    assert!(result.items[2].thread_root.is_none());
    assert!(result.items[3].thread_root.is_none());
    assert_eq!(result.missing_keys, 0);
    assert_eq!(result.skipped_items, 0);
    session.shutdown().await;
}

#[tokio::test]
async fn gallery_edits_cannot_retarget_original_thread_identity() {
    let fixture = Fixture::new(
        &["$thread-file", "$room-file"],
        &[
            ("$thread-file", Relations::EditedWithThread),
            ("$room-file", Relations::EditedWithThread),
        ],
    );
    fixture.state.lock().unwrap().history[0]["content"]["m.relates_to"] =
        thread_relation("$original-thread");
    let session = fixture.session().await;
    let result = page(&session, "initial-page").await.unwrap();
    assert_eq!(result.items.len(), 2);
    assert_eq!(
        result.items[0].thread_root.as_deref(),
        Some("$original-thread")
    );
    assert!(result.items[1].thread_root.is_none());
    assert!(
        result
            .items
            .iter()
            .all(|item| item.attachment.name == "latest.bin")
    );
    session.shutdown().await;
}

#[tokio::test]
async fn gallery_thread_metadata_ignores_malformed_redacted_and_replacement_events() {
    let fixture = Fixture::new(&[], &[]);
    {
        let mut state = fixture.state.lock().unwrap();
        for (id, relation) in [
            (
                "$invalid-id",
                json!({"rel_type":"m.thread", "event_id":"invalid"}),
            ),
            ("$missing-id", json!({"rel_type":"m.thread"})),
            (
                "$invalid-flag",
                json!({"rel_type":"m.thread", "event_id":"$root", "is_falling_back":"true"}),
            ),
            (
                "$other-relation",
                json!({"rel_type":"m.reference", "event_id":"$root"}),
            ),
        ] {
            let mut event = original(id);
            event["content"]["m.relates_to"] = relation;
            state.history.push(event);
        }
        let mut redacted = original("$redacted-thread-file");
        redacted["content"]["m.relates_to"] = thread_relation("$redacted-thread");
        redacted["unsigned"] = json!({"redacted_because":{
            "type":"m.room.redaction", "event_id":"$redaction", "sender":SENDER,
            "origin_server_ts":2, "content":{}, "redacts":"$redacted-thread-file"
        }});
        state.history.push(redacted);
        let mut replacement = edit("$absent-original", "$replacement", SENDER, "replacement");
        replacement["content"]["m.new_content"]["m.relates_to"] =
            thread_relation("$replacement-thread");
        state.history.push(replacement);
    }
    let session = fixture.session().await;
    let result = page(&session, "initial-page").await.unwrap();
    assert_eq!(result.items.len(), 4);
    assert!(result.items.iter().all(|item| item.thread_root.is_none()));
    assert!(result.items.iter().all(|item| !matches!(
        item.event_id.as_str(),
        "$redacted-thread-file" | "$replacement"
    )));
    let requests = fixture.state.lock().unwrap().relation_requests.clone();
    assert!(!requests.contains_key("$redacted-thread-file"));
    assert!(!requests.contains_key("$replacement"));
    session.shutdown().await;
}

#[tokio::test]
async fn gallery_reverse_filter_preserves_original_and_edited_thread_identity() {
    let fixture = filtered_fixture(EditFilter::Supported);
    {
        let mut state = fixture.state.lock().unwrap();
        state.history[0]["content"]["m.relates_to"] = thread_relation("$unedited-thread");
        state.history[1] = text_original("$edited");
        state.history[1]["content"]["m.relates_to"] = thread_relation("$edited-thread");
    }
    let session = fixture.session().await;
    let result = page(&session, "initial-page").await.unwrap();
    assert_eq!(result.items.len(), FILTER_IDS.len());
    assert_eq!(
        result.items[0].thread_root.as_deref(),
        Some("$unedited-thread")
    );
    assert_eq!(
        result.items[1].thread_root.as_deref(),
        Some("$edited-thread")
    );
    assert_eq!(result.items[1].attachment.name, "latest.bin");
    let requests = fixture.state.lock().unwrap().relation_requests.clone();
    assert!(!requests.contains_key("$first"));
    assert_eq!(requests["$edited"], 1);
    session.shutdown().await;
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
async fn stickers_outside_the_timeline_project_and_download_as_images() {
    let fixture = Fixture::new(&["$sticker"], &[("$sticker", Relations::Empty)]);
    {
        let mut state = fixture.state.lock().unwrap();
        state.history[0]["type"] = json!("m.sticker");
        state.history[0]["content"] = json!({
            "body": "Waving cat", "url": "mxc://localhost/wave",
            "info": {"mimetype": "image/png", "w": 128, "h": 128, "size": 4}
        });
    }
    let session = fixture.session().await;
    let room = session.room(ROOM).unwrap();
    let event = room
        .event(EventId::parse("$sticker").unwrap().as_ref(), None)
        .await
        .unwrap();
    let content = TimelineItemContent::from_event(&room, event).await.unwrap();
    assert!(content.is_sticker());
    let projected = attachment(&content, None, None).unwrap();
    assert!(projected.image);
    assert!(!projected.encrypted);
    assert_eq!(projected.name, "Waving cat.png");
    assert_eq!(projected.mime, "image/png");
    assert_eq!(projected.size, 4);
    assert!(reply_image(&content).is_some());
    download(&session, "$sticker", Some(projected.content_revision))
        .await
        .unwrap();
    assert_eq!(fixture.state.lock().unwrap().downloads, ["localhost/wave"]);
    assert!(fixture.state.lock().unwrap().relation_requests.is_empty());
    session.shutdown().await;
}

#[tokio::test]
async fn sticker_send_rejects_replaced_media_and_accepts_a_fresh_selection() {
    use matrix_sdk::send_queue::LocalEchoContent;
    let fixture = Fixture::new(&[], &[]);
    let session = fixture.session().await;
    session.client.send_queue().set_enabled(false).await;
    let pack_event = "im.ponies.user_emotes";
    let replace_pack = |animal: &'static str| {
        let session = &session;
        async move {
            let mut changes = matrix_sdk::StateChanges::default();
            let event = json!({
                "type": pack_event,
                "content": {"images":{"wave":{"url": format!("mxc://localhost/{animal}"), "body": animal}}}
            });
            changes
                .account_data
                .insert(pack_event.into(), serde_json::from_value(event).unwrap());
            session
                .client
                .state_store()
                .save_changes(&changes)
                .await
                .unwrap();
        }
    };
    replace_pack("Cat").await;
    let catalog = session.sticker_packs(ROOM.into()).await.unwrap();
    let pack = &catalog.packs[0];
    let chosen = &pack.stickers[0];
    assert_eq!(chosen.body, "Cat");
    replace_pack("Dog").await;
    let send = |pack: &StickerPack, item: &StickerItem| {
        session.send_sticker(
            ROOM.into(),
            pack.id.clone(),
            item.shortcode.clone(),
            item.url.clone(),
            None,
        )
    };
    let queue = session.room(ROOM).unwrap().send_queue();
    assert_eq!(
        send(pack, chosen).await.unwrap_err().kind,
        CoreErrorKind::InvalidInput
    );
    assert!(queue.subscribe().await.unwrap().0.is_empty());
    let refreshed = session.sticker_packs(ROOM.into()).await.unwrap();
    let current = &refreshed.packs[0];
    send(current, &current.stickers[0]).await.unwrap();
    let (echoes, _) = queue.subscribe().await.unwrap();
    let event = echoes
        .iter()
        .find_map(|echo| {
            let LocalEchoContent::Event {
                serialized_event, ..
            } = &echo.content
            else {
                return None;
            };
            let (raw, kind) = serialized_event.raw();
            (kind == "m.sticker").then(|| serde_json::from_str::<Value>(raw.json().get()).unwrap())
        })
        .expect("queued m.sticker");
    assert_eq!(event["body"], "Dog");
    assert_eq!(event["url"], "mxc://localhost/Dog");
    session.shutdown().await;
}

#[tokio::test]
async fn gallery_lists_plaintext_stickers_with_the_rooms_images() {
    let fixture = Fixture::new(&["$photo", "$sticker"], &[]);
    {
        let mut state = fixture.state.lock().unwrap();
        state.history[1]["type"] = json!("m.sticker");
        state.history[1]["content"] = json!({
            "body": "Waving cat", "url": "mxc://localhost/wave",
            "info": {"mimetype": "image/png", "w": 128, "h": 128, "size": 4}
        });
    }
    let session = fixture.session().await;
    let page = page(&session, "initial-page").await.unwrap();
    assert_eq!(page.scanned, 2);
    let sticker = page
        .items
        .iter()
        .find(|item| item.event_id == "$sticker")
        .expect("an unencrypted room's stickers are listed");
    assert!(sticker.attachment.image);
    assert_eq!(sticker.attachment.name, "Waving cat.png");
    assert!(page.items.iter().any(|item| item.event_id == "$photo"));
    session.shutdown().await;
}

#[tokio::test]
async fn quoted_image_thumbnail_files_stay_within_the_preview_limit() {
    let fixture = Fixture::new(&["$photo"], &[("$photo", Relations::Empty)]);
    fixture.state.lock().unwrap().history[0]["content"] = json!({
        "msgtype": "m.image", "body": "photo.png", "url": "mxc://localhost/photo",
        "info": {"mimetype": "image/png", "thumbnail_url": "mxc://localhost/oversized-thumbnail"}
    });
    let session = fixture.session().await;
    let room = session.room(ROOM).unwrap();
    let event = room
        .event(EventId::parse("$photo").unwrap().as_ref(), None)
        .await
        .unwrap();
    let content = TimelineItemContent::from_event(&room, event).await.unwrap();
    let revision = reply_image(&content).unwrap().content_revision;
    let thumbnail = session
        .reply_image_thumbnail(ROOM.to_owned(), "$photo".to_owned(), revision)
        .await;
    assert!(!matches!(thumbnail, Ok(Some(_))));
    // The sender-chosen file is refused at the preview limit, so nothing is
    // cached: each later mount requests it again and stops at that limit,
    // instead of reading up to 16 MiB and discarding it.
    let request = MediaRequestParameters {
        source: MediaSource::Plain("mxc://localhost/oversized-thumbnail".into()),
        format: MediaFormat::File,
    };
    let cached = session
        .client
        .media_store()
        .lock()
        .await
        .unwrap()
        .get_media_content(&request)
        .await
        .unwrap();
    assert!(cached.is_none());
    assert_eq!(
        fixture.state.lock().unwrap().downloads,
        ["localhost/oversized-thumbnail"]
    );
    session.shutdown().await;
}

#[tokio::test]
async fn sending_a_personal_pack_sticker_does_not_contact_the_sticker_widget() {
    // A sticker-widget host that is reachable but would answer nothing.
    let host = TcpListener::bind("127.0.0.1:0").unwrap();
    host.set_nonblocking(true).unwrap();
    let widget = format!("https://{}/web/", host.local_addr().unwrap());
    let fixture = Fixture::new(&[], &[]);
    let session = fixture.session().await;
    session.client.send_queue().set_enabled(false).await;
    let mut changes = matrix_sdk::StateChanges::default();
    for event in [
        json!({
            "type": "im.ponies.user_emotes",
            "content": {"images": {"wave": {"url": "mxc://localhost/Cat", "body": "Cat"}}}
        }),
        json!({
            "type": "m.widgets",
            "content": {"picker": {"content": {"type": "m.stickerpicker", "url": widget}}}
        }),
    ] {
        changes.account_data.insert(
            event["type"].as_str().unwrap().into(),
            serde_json::from_value(event).unwrap(),
        );
    }
    session
        .client
        .state_store()
        .save_changes(&changes)
        .await
        .unwrap();
    let started = std::time::Instant::now();
    tokio::time::timeout(
        Duration::from_secs(30),
        session.send_sticker(
            ROOM.into(),
            r#"["user","im.ponies.user_emotes"]"#.into(),
            "wave".into(),
            "mxc://localhost/Cat".into(),
            None,
        ),
    )
    .await
    .unwrap()
    .unwrap();
    assert!(
        matches!(host.accept(), Err(error) if error.kind() == std::io::ErrorKind::WouldBlock),
        "the send contacted the sticker-widget host and waited {:?}",
        started.elapsed()
    );
    session.shutdown().await;
}

#[test]
fn sticker_file_names_never_contain_path_separators() {
    assert_eq!(
        sticker_file_name("a/b\\c:d", Some("image/gif")),
        "a_b_c_d.gif"
    );
    assert_eq!(sticker_file_name("  ", None), "sticker");
    assert_eq!(sticker_file_name(&"x".repeat(200), None).len(), 64);
}

#[tokio::test]
async fn quoted_image_outside_the_timeline_checks_the_target_before_both_downloads() {
    let fixture = Fixture::new(&["$photo"], &[("$photo", Relations::Empty)]);
    fixture.state.lock().unwrap().history[0]["content"] = json!({
        "msgtype": "m.image", "body": "photo.png", "url": "mxc://localhost/photo",
        "info":{"mimetype":"image/png", "thumbnail_url":"mxc://localhost/small"}
    });
    let session = fixture.session().await;
    let room = session.room(ROOM).unwrap();
    let event = room
        .event(EventId::parse("$photo").unwrap().as_ref(), None)
        .await
        .unwrap();
    let content = TimelineItemContent::from_event(&room, event).await.unwrap();
    let revision = reply_image(&content).unwrap().content_revision;
    assert!(
        session
            .reply_image_thumbnail(ROOM.to_owned(), "$photo".to_owned(), revision.clone())
            .await
            .unwrap()
            .is_some()
    );
    download(&session, "$photo", Some(revision.clone()))
        .await
        .unwrap();
    assert_eq!(
        fixture.state.lock().unwrap().downloads,
        ["localhost/small", "localhost/photo"]
    );
    fixture
        .state
        .lock()
        .unwrap()
        .relations
        .insert("$photo".to_owned(), Relations::Edited);
    assert!(
        session
            .reply_image_thumbnail(ROOM.to_owned(), "$photo".to_owned(), revision.clone())
            .await
            .is_err()
    );
    assert!(download(&session, "$photo", Some(revision)).await.is_err());
    assert_eq!(fixture.state.lock().unwrap().downloads.len(), 2);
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

#[tokio::test]
async fn supported_reverse_filter_reduces_a_full_gallery_page_without_weakening_downloads() {
    let fixture = Fixture::new(&[], &[]);
    {
        let mut state = fixture.state.lock().unwrap();
        state.edit_filter = Some(EditFilter::Supported);
        state.history = (0..100)
            .map(|index| {
                let id = format!("$item-{index}");
                if index < 10 {
                    original(&id)
                } else {
                    text_original(&id)
                }
            })
            .collect();
    }
    let session = fixture.session().await;
    let result = page(&session, "caller-cursor").await.unwrap();
    assert_eq!(result.scanned, 100);
    assert_eq!(result.items.len(), 10);
    assert_eq!(result.missing_keys, 0);
    assert_eq!(result.skipped_items, 0);
    assert_eq!(result.next_batch.as_deref(), Some("older-page"));
    {
        let state = fixture.state.lock().unwrap();
        assert_eq!(
            state.relation_requests,
            HashMap::from([("$item-99".to_owned(), 1)])
        );
        assert_eq!(
            state.mirror_requests,
            [(Some("caller-cursor".to_owned()), "older-page".to_owned())]
        );
        assert_eq!(state.filtered_requests, state.mirror_requests);
        assert!(state.downloads.is_empty());
    }

    // A later edit must still be checked before a selected attachment is
    // downloaded. The gallery's no-edit evidence is local to that one call.
    let selected = result
        .items
        .iter()
        .find(|item| item.event_id == "$item-0")
        .unwrap();
    fixture
        .state
        .lock()
        .unwrap()
        .relations
        .insert("$item-0".to_owned(), Relations::Edited);
    let changed = download(
        &session,
        "$item-0",
        Some(selected.attachment.content_revision.clone()),
    )
    .await
    .unwrap_err();
    assert_eq!(changed.kind, CoreErrorKind::InvalidInput);
    assert!(fixture.state.lock().unwrap().downloads.is_empty());
    session.shutdown().await;
}

#[tokio::test]
async fn reverse_filter_preserves_text_to_media_edits_including_the_excluded_boundary() {
    let fixture = filtered_fixture(EditFilter::Supported);
    {
        let mut state = fixture.state.lock().unwrap();
        state.history[1] = text_original("$edited");
        *state.history.last_mut().unwrap() = text_original("$boundary");
        state
            .relations
            .insert("$boundary".to_owned(), Relations::Edited);
    }
    let session = fixture.session().await;
    // No `from` must stay absent; the response's `start` is deliberately not
    // a supported input cursor in this fixture.
    let result = session.room_media(ROOM.to_owned(), None).await.unwrap();
    assert_eq!(result.items.len(), 10);
    assert_eq!(result.items[1].event_id, "$edited");
    assert_eq!(result.items[1].attachment.name, "latest.bin");
    assert_eq!(result.items.last().unwrap().event_id, "$boundary");
    assert_eq!(result.items.last().unwrap().attachment.name, "latest.bin");
    {
        let state = fixture.state.lock().unwrap();
        assert_eq!(
            state.relation_requests,
            HashMap::from([("$edited".to_owned(), 1), ("$boundary".to_owned(), 1),])
        );
        assert_eq!(state.mirror_requests, [(None, "older-page".to_owned())]);
        assert_eq!(state.filtered_requests, state.mirror_requests);
    }
    // Refresh must observe a newly arriving edit, without waiting for sync or
    // invalidating a second cache. Removing an edit must restore the original.
    {
        let mut state = fixture.state.lock().unwrap();
        state
            .relations
            .insert("$first".to_owned(), Relations::Edited);
        state.relations.remove("$edited");
    }
    let refreshed = page(&session, "caller-cursor").await.unwrap();
    assert_eq!(refreshed.items.len(), 9);
    assert_eq!(refreshed.items[0].event_id, "$first");
    assert_eq!(refreshed.items[0].attachment.name, "latest.bin");
    assert!(
        refreshed
            .items
            .iter()
            .all(|item| item.event_id != "$edited")
    );
    session.shutdown().await;
}

#[tokio::test]
async fn an_empty_filtered_page_with_a_cursor_does_not_hide_a_later_edit() {
    let fixture = filtered_fixture(EditFilter::EmptyThenEdited);
    fixture.state.lock().unwrap().history[1] = text_original("$edited");
    let session = fixture.session().await;
    let result = page(&session, "caller-cursor").await.unwrap();
    assert_eq!(result.items.len(), 10);
    assert_eq!(result.items[1].attachment.name, "latest.bin");
    {
        let state = fixture.state.lock().unwrap();
        assert_eq!(
            state.filtered_requests,
            [
                (Some("caller-cursor".to_owned()), "older-page".to_owned()),
                (Some("filtered-next".to_owned()), "older-page".to_owned()),
            ]
        );
        assert_eq!(
            state.relation_requests,
            HashMap::from([("$edited".to_owned(), 1), ("$boundary".to_owned(), 1),])
        );
    }
    session.shutdown().await;
}

#[tokio::test]
async fn unsupported_or_unproven_filter_results_keep_all_original_revision_checks() {
    for mode in [
        EditFilter::Ignored,
        EditFilter::Rejected,
        EditFilter::Unavailable,
        EditFilter::RepeatedCursor,
        EditFilter::TooManyPages,
        EditFilter::Oversized,
        EditFilter::MalformedId,
        EditFilter::MalformedMirror,
        EditFilter::ForeignRoom,
        EditFilter::DuplicateAcrossPages,
        EditFilter::MissingChunk,
    ] {
        let fixture = filtered_fixture(mode);
        fixture.state.lock().unwrap().history[1] = text_original("$edited");
        let session = fixture.session().await;
        let result = page(&session, "caller-cursor").await.unwrap();
        assert_eq!(result.items.len(), 10, "mode: {mode:?}");
        assert_eq!(
            result.items[1].attachment.name, "latest.bin",
            "mode: {mode:?}"
        );
        assert_eq!(result.skipped_items, 0, "mode: {mode:?}");
        {
            let state = fixture.state.lock().unwrap();
            assert_eq!(
                state.relation_requests,
                FILTER_IDS
                    .into_iter()
                    .map(|id| (id.to_owned(), 1))
                    .collect::<HashMap<_, _>>(),
                "mode: {mode:?}"
            );
            assert!(state.filtered_requests.len() <= 2, "mode: {mode:?}");
            assert!(state.mirror_requests.len() <= 1, "mode: {mode:?}");
            assert!(state.downloads.is_empty());
        }
        session.shutdown().await;
    }
}

#[tokio::test]
async fn partial_mirror_coverage_never_marks_uncovered_events_as_unedited() {
    let fixture = filtered_fixture(EditFilter::PartialMirror);
    fixture.state.lock().unwrap().history[1] = text_original("$edited");
    let session = fixture.session().await;
    let result = page(&session, "caller-cursor").await.unwrap();
    assert_eq!(result.items.len(), 10);
    assert_eq!(result.items[1].attachment.name, "latest.bin");
    assert_eq!(
        fixture.state.lock().unwrap().relation_requests,
        FILTER_IDS
            .into_iter()
            .skip(1)
            .map(|id| (id.to_owned(), 1))
            .collect::<HashMap<_, _>>()
    );
    session.shutdown().await;
}

#[tokio::test]
async fn optional_filter_has_one_deadline_across_its_requests() {
    let fixture = filtered_fixture(EditFilter::SlowRequests);
    let session = fixture.session().await;
    let result = page(&session, "caller-cursor").await.unwrap();
    assert_eq!(result.items.len(), 10);
    assert_eq!(result.items[1].attachment.name, "latest.bin");
    {
        let state = fixture.state.lock().unwrap();
        assert_eq!(state.mirror_requests.len(), 1);
        assert_eq!(state.filtered_requests.len(), 1);
        // Completing both slow requests would skip the unchanged roots. The
        // shared deadline must instead discard all negative scan evidence.
        assert_eq!(state.relation_requests.len(), 10);
        assert!(state.relation_requests.values().all(|count| *count == 1));
    }
    session.shutdown().await;
}

#[tokio::test]
async fn small_pages_and_unadvertised_servers_bypass_optional_filter_requests() {
    for count in [2, 8] {
        for advertised in [false, true] {
            let fixture = Fixture::new(&FILTER_IDS[..count], &[("$edited", Relations::Edited)]);
            if advertised {
                fixture.state.lock().unwrap().edit_filter = Some(EditFilter::Supported);
            }
            let session = fixture.session().await;
            let result = page(&session, "caller-cursor").await.unwrap();
            assert_eq!(result.items.len(), count);
            {
                let state = fixture.state.lock().unwrap();
                assert_eq!(state.relation_requests.len(), count);
                assert!(state.mirror_requests.is_empty());
                assert!(state.filtered_requests.is_empty());
            }
            session.shutdown().await;
        }
    }
    let fixture = Fixture::new(&FILTER_IDS, &[]);
    let session = fixture.session().await;
    assert_eq!(
        page(&session, "caller-cursor").await.unwrap().items.len(),
        10
    );
    {
        let state = fixture.state.lock().unwrap();
        assert_eq!(state.relation_requests.len(), 10);
        assert!(state.mirror_requests.is_empty());
        assert!(state.filtered_requests.is_empty());
    }
    session.shutdown().await;
}
