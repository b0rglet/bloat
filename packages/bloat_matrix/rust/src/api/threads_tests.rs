//! Thread previews through the real SDK /threads response and crypto paths.
use super::*;
use matrix_sdk::{
    Client,
    authentication::{SessionTokens, matrix::MatrixSession},
    config::RequestConfig,
    deserialized_responses::{
        AlgorithmInfo, EncryptionInfo, UnableToDecryptInfo, UnableToDecryptReason,
        VerificationLevel, VerificationState,
    },
    ruma::{
        UserId,
        api::{MatrixVersion, client::room::create_room},
        device_id, room_id, user_id,
    },
};
use matrix_sdk_crypto::OlmMachine;
use serde_json::{Value, json};
use std::{
    collections::BTreeMap,
    io::{Read, Write},
    net::{TcpListener, TcpStream},
    sync::atomic::{AtomicBool, Ordering},
    time::Duration,
};

const ROOM: &str = "!threads:localhost";
const SENDER: &str = "@author:localhost";

struct Fixture {
    origin: String,
    stop: Arc<AtomicBool>,
    worker: Option<std::thread::JoinHandle<()>>,
}

impl Fixture {
    fn new(chunk: Vec<Value>) -> Self {
        Self::with_names(chunk, json!({}), Vec::new())
    }

    fn with_names(chunk: Vec<Value>, root: Value, names: Vec<Value>) -> Self {
        Self::serve(move |target| {
            if target.contains("/createRoom") {
                json!({"room_id": ROOM})
            } else if target.contains("/threads") {
                json!({"chunk": chunk, "next_batch": "next-threads"})
            } else if target.contains("/relations/") {
                assert!(target.contains("moe.crafty.matrix.thread_name"));
                assert!(!target.contains("/m.room.encrypted"));
                json!({"chunk": names})
            } else if target.contains("/event/") {
                root.clone()
            } else {
                json!({})
            }
        })
    }

    /// Answers each request target with [respond]'s body, except the room
    /// encryption state, which is missing.
    fn serve(respond: impl Fn(&str) -> Value + Send + 'static) -> Self {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        listener.set_nonblocking(true).unwrap();
        let origin = format!("http://{}", listener.local_addr().unwrap());
        let stop = Arc::new(AtomicBool::new(false));
        let stopping = stop.clone();
        let worker = std::thread::spawn(move || {
            while !stopping.load(Ordering::SeqCst) {
                let (mut socket, _) = match listener.accept() {
                    Ok(value) => value,
                    Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => {
                        std::thread::sleep(Duration::from_millis(2));
                        continue;
                    }
                    Err(error) => panic!("Thread fixture accept failed: {error}"),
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
                let missing = target.contains("/state/m.room.encryption");
                let body = if missing {
                    json!({"errcode": "M_NOT_FOUND", "error": "No encryption"})
                } else {
                    respond(&target)
                }
                .to_string();
                let status = if missing { "404 Not Found" } else { "200 OK" };
                let _ = write!(
                    socket,
                    "HTTP/1.1 {status}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                    body.len()
                );
            }
        });
        Self {
            origin,
            stop,
            worker: Some(worker),
        }
    }

    async fn session(&self) -> ChatSession {
        let client = Client::builder()
            .homeserver_url(&self.origin)
            .server_versions([MatrixVersion::V1_15])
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
                    user_id: UserId::parse("@reader:localhost").unwrap(),
                    device_id: "READER".into(),
                },
                tokens: SessionTokens {
                    access_token: "synthetic-thread-token".into(),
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
                result.expect("thread fixture worker failed");
            }
        }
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

fn message(id: &str, body: &str) -> Value {
    json!({
        "type": "m.room.message", "room_id": ROOM, "event_id": id,
        "sender": SENDER, "origin_server_ts": 11,
        "content": {"msgtype": "m.text", "body": body}
    })
}

fn edit(id: &str, target: &str, body: &str) -> Value {
    let mut value = message(id, "* replacement fallback must never be displayed");
    value["origin_server_ts"] = json!(22);
    value["content"]["m.new_content"] = json!({"msgtype": "m.text", "body": body});
    value["content"]["m.relates_to"] = json!({"rel_type": "m.replace", "event_id": target});
    value
}

fn bundle(mut original: Value, replacement: Value) -> Value {
    original["unsigned"]["m.relations"]["m.replace"] = replacement;
    original
}

fn with_latest(mut root: Value, latest: Value) -> Value {
    root["unsigned"]["m.relations"]["m.thread"] =
        json!({"latest_event": latest, "count": 2, "current_user_participated": true});
    root
}

fn raw(value: &Value) -> TimelineEvent {
    TimelineEvent::from_plaintext(Raw::new(value).unwrap().cast_unchecked())
}

fn encryption_info(state: VerificationState) -> Arc<EncryptionInfo> {
    Arc::new(EncryptionInfo {
        sender: UserId::parse(SENDER).unwrap(),
        sender_device: None,
        forwarder: None,
        algorithm_info: AlgorithmInfo::MegolmV1AesSha2 {
            curve25519_key: "fixture".into(),
            sender_claimed_keys: Default::default(),
            session_id: None,
        },
        verification_state: state,
    })
}

fn decrypted(value: &Value, replacement: Option<UnsignedDecryptionResult>) -> TimelineEvent {
    TimelineEvent::from_decrypted(
        DecryptedRoomEvent {
            event: Raw::new(value).unwrap().cast_unchecked(),
            encryption_info: encryption_info(VerificationState::Verified),
            unsigned_encryption_info: replacement
                .map(|result| BTreeMap::from([(UnsignedEventLocation::RelationsReplace, result)])),
        },
        None,
    )
}

#[tokio::test]
async fn thread_directory_resolves_bundled_root_and_latest_reply_edits() {
    let mut latest = message("$reply", "Original reply");
    latest["origin_server_ts"] = json!(12);
    latest["content"]["m.relates_to"] = json!({
        "rel_type": "m.thread", "event_id": "$root",
        "m.in_reply_to": {"event_id": "$root"}, "is_falling_back": true
    });
    let root = with_latest(
        bundle(
            message("$root", "Original root"),
            edit("$root-edit", "$root", "Corrected root"),
        ),
        bundle(latest, edit("$reply-edit", "$reply", "Corrected reply")),
    );
    let fixture = Fixture::new(vec![root, message("$unchanged", "Unchanged")]);
    let session = fixture.session().await;
    let sdk_root = session
        .room(ROOM)
        .unwrap()
        .list_threads(Default::default())
        .await
        .unwrap()
        .chunk
        .remove(0);
    // The SDK dates the bundled latest reply no later than its root, which
    // would sort recent activity by creation date. The directory keeps the
    // reply's own time.
    assert_eq!(
        sdk_root
            .bundled_latest_thread_event()
            .unwrap()
            .timestamp()
            .unwrap()
            .get(),
        11u32.into()
    );
    let page = session.list_threads(ROOM.to_string(), None).await.unwrap();
    assert_eq!(page.next_batch.as_deref(), Some("next-threads"));
    assert_eq!(page.items.len(), 2);
    let thread = &page.items[0];
    assert_eq!(thread.reply_count, 2);
    assert_eq!(thread.root.body, "Corrected root");
    assert_eq!(thread.root.event_id, "$root");
    assert_eq!(thread.root.sender_id, SENDER);
    assert_eq!(thread.root.timestamp_ms, 11);
    let latest = thread.latest.as_ref().unwrap();
    assert_eq!(latest.body, "Corrected reply");
    assert_eq!(latest.event_id, "$reply");
    assert_eq!(latest.sender_id, SENDER);
    assert_eq!(latest.timestamp_ms, 12);
    assert_eq!(page.items[1].root.body, "Unchanged");
    assert!(page.items[1].latest.is_none());
}

#[tokio::test]
async fn thread_previews_reject_invalid_and_malformed_bundled_edits() {
    let fixture = Fixture::new(vec![]);
    let session = fixture.session().await;
    let room = session.room(ROOM).unwrap();
    let valid = edit("$edit", "$root", "Corrected");
    let mut cases = Vec::new();
    for (name, pointer, value) in [
        ("sender", "/sender", json!("@other:localhost")),
        ("room", "/room_id", json!("!other:localhost")),
        ("type", "/type", json!("m.sticker")),
        ("target", "/content/m.relates_to/event_id", json!("$other")),
        (
            "relation",
            "/content/m.relates_to/rel_type",
            json!("m.thread"),
        ),
        (
            "new content",
            "/content/m.new_content",
            json!({"body": "Invalid"}),
        ),
        ("new body", "/content/m.new_content/body", json!(false)),
    ] {
        let mut invalid = valid.clone();
        *invalid.pointer_mut(pointer).unwrap() = value;
        cases.push((name, invalid));
    }
    let mut no_new_content = valid.clone();
    no_new_content["content"]
        .as_object_mut()
        .unwrap()
        .remove("m.new_content");
    cases.push(("missing new content", no_new_content));
    let mut state_event = valid.clone();
    state_event["state_key"] = json!("");
    cases.push(("state event", state_event));
    let mut redacted = valid.clone();
    redacted["unsigned"]["redacted_because"] = redaction();
    cases.push(("redacted with retained content", redacted));
    let mut empty = valid;
    empty["content"] = json!({});
    cases.push(("empty content", empty));
    cases.push(("non-event", json!("invalid")));
    for (name, invalid) in cases {
        let original = raw(&bundle(message("$root", "Original"), invalid));
        let preview = thread_preview(&room, original).await.unwrap();
        assert_eq!(preview.body, "Original", "{name}");
        assert_eq!(preview.kind, MessageKind::Text, "{name}");
    }
}

fn redaction() -> Value {
    json!({
        "type": "m.room.redaction", "event_id": "$redaction", "sender": SENDER,
        "origin_server_ts": 33, "content": {}, "redacts": "$root"
    })
}

#[tokio::test]
async fn thread_previews_do_not_revive_redacted_originals() {
    let fixture = Fixture::new(vec![]);
    let session = fixture.session().await;
    let room = session.room(ROOM).unwrap();
    let mut original = bundle(
        message("$root", "Removed"),
        edit("$edit", "$root", "Revived"),
    );
    original["unsigned"]["redacted_because"] = redaction();
    let preview = thread_preview(&room, raw(&original)).await.unwrap();
    assert_eq!(preview.body, "Message removed");
    assert_eq!(preview.kind, MessageKind::Redacted);
}

#[test]
fn plaintext_stickers_and_polls_in_encrypted_rooms_are_sent_in_clear() {
    use super::super::presentation::cached_authenticity;
    let event = |kind: &str, content: Value| {
        raw(&json!({
            "type": kind, "room_id": ROOM, "event_id": format!("${kind}"),
            "sender": SENDER, "origin_server_ts": 11, "content": content
        }))
    };
    for plaintext in [
        event(
            "m.room.message",
            json!({"msgtype": "m.text", "body": "Hello"}),
        ),
        event(
            "m.sticker",
            json!({"body": "Cat", "url": "mxc://localhost/cat", "info": {}}),
        ),
        event(
            "m.poll.start",
            json!({"m.poll": {"question": {"m.text": [{"body": "Lunch?"}]}, "answers": []}}),
        ),
    ] {
        assert_eq!(
            cached_authenticity(&plaintext, true),
            Authenticity::SentInClear
        );
        assert_eq!(
            cached_authenticity(&plaintext, false),
            Authenticity::Unknown
        );
    }
    // An encrypted event awaiting its keys has no plaintext to warn about.
    let pending = event(
        "m.room.encrypted",
        json!({"algorithm": "m.megolm.v1.aes-sha2"}),
    );
    assert_eq!(cached_authenticity(&pending, true), Authenticity::Unknown);
}

#[tokio::test]
async fn thread_previews_use_the_selected_replacements_authenticity() {
    let fixture = Fixture::new(vec![]);
    let session = fixture.session().await;
    let room = session.room(ROOM).unwrap();
    let value = bundle(
        message("$root", "Original"),
        edit("$edit", "$root", "Corrected"),
    );
    for (state, expected) in [
        (VerificationState::Verified, Authenticity::Verified),
        (
            VerificationState::Unverified(VerificationLevel::VerificationViolation),
            Authenticity::VerificationViolation,
        ),
        (
            VerificationState::Unverified(VerificationLevel::MismatchedSender),
            Authenticity::MismatchedSender,
        ),
    ] {
        let event = decrypted(
            &value,
            Some(UnsignedDecryptionResult::Decrypted(encryption_info(state))),
        );
        let preview = thread_preview(&room, event).await.unwrap();
        assert_eq!(preview.body, "Corrected");
        assert_eq!(preview.authenticity, expected);
        assert_eq!(preview.event_id, "$root");
    }
}

#[tokio::test]
async fn thread_previews_reject_plaintext_downgrades_and_unvalidated_utd_edits() {
    let fixture = Fixture::new(vec![]);
    let session = fixture.session().await;
    let room = session.room(ROOM).unwrap();
    let value = bundle(
        message("$root", "Original"),
        edit("$edit", "$root", "Untrusted"),
    );
    for metadata in [
        None,
        Some(UnsignedDecryptionResult::UnableToDecrypt(
            UnableToDecryptInfo {
                session_id: Some("missing-session".into()),
                reason: UnableToDecryptReason::Unknown,
            },
        )),
    ] {
        let preview = thread_preview(&room, decrypted(&value, metadata))
            .await
            .unwrap();
        assert_eq!(preview.body, "Original");
        assert_eq!(preview.authenticity, Authenticity::Verified);
    }
}

async fn sender() -> OlmMachine {
    let machine = OlmMachine::new(user_id!("@author:localhost"), device_id!("AUTHOR")).await;
    machine
        .share_room_key(
            room_id!("!threads:localhost"),
            std::iter::empty(),
            matrix_sdk_crypto::EncryptionSettings::default(),
        )
        .await
        .unwrap();
    machine
}

async fn encrypt(machine: &OlmMachine, event: Value) -> Value {
    encrypt_type(machine, event, "m.room.message").await
}

async fn encrypt_type(machine: &OlmMachine, event: Value, kind: &str) -> Value {
    let content = Raw::new(&event["content"]).unwrap().cast_unchecked();
    let encrypted = machine
        .encrypt_room_event_raw(room_id!("!threads:localhost"), kind, &content)
        .await
        .unwrap();
    json!({
        "type": "m.room.encrypted", "room_id": ROOM,
        "event_id": event["event_id"], "sender": event["sender"],
        "origin_server_ts": event["origin_server_ts"], "content": encrypted.content
    })
}

async fn import_keys(session: &ChatSession, machine: &OlmMachine) {
    let keys = machine.store().export_room_keys(|_| true).await.unwrap();
    let encrypted =
        matrix_sdk_crypto::encrypt_room_key_export(&keys, "synthetic-fixture", 1).unwrap();
    let mut file = tempfile::NamedTempFile::new().unwrap();
    file.write_all(encrypted.as_bytes()).unwrap();
    let imported = session
        .client
        .encryption()
        .import_room_keys(file.path().to_owned(), "synthetic-fixture")
        .await
        .unwrap();
    assert!(imported.imported_count > 0);
}

#[tokio::test]
async fn encrypted_thread_directory_decrypts_nested_latest_reply_edits_with_the_sdk() {
    let machine = sender().await;
    let root_edit = encrypt(
        &machine,
        edit("$root-edit", "$root", "Encrypted corrected root"),
    )
    .await;
    let latest_edit = encrypt(
        &machine,
        edit("$reply-edit", "$reply", "Encrypted corrected reply"),
    )
    .await;
    let root = encrypt(&machine, message("$root", "Encrypted original root")).await;
    let latest = encrypt(&machine, message("$reply", "Encrypted original reply")).await;
    let fixture = Fixture::new(vec![with_latest(
        bundle(root, root_edit),
        bundle(latest, latest_edit.clone()),
    )]);
    let session = fixture.session().await;
    import_keys(&session, &machine).await;
    let room = session.room(ROOM).unwrap();
    let sdk_root = room
        .list_threads(Default::default())
        .await
        .unwrap()
        .chunk
        .remove(0);
    assert!(matches!(
        sdk_root
            .kind
            .unsigned_encryption_map()
            .unwrap()
            .get(&UnsignedEventLocation::RelationsReplace),
        Some(UnsignedDecryptionResult::Decrypted(_))
    ));
    let sdk_latest = sdk_root.bundled_latest_thread_event().unwrap();
    assert!(sdk_latest.encryption_info().is_some());
    assert!(sdk_latest.kind.unsigned_encryption_map().is_none());
    let latest_json: Value = serde_json::from_str(sdk_latest.raw().json().get()).unwrap();
    assert_eq!(
        latest_json["unsigned"]["m.relations"]["m.replace"]["type"],
        "m.room.encrypted"
    );
    let expected_source = room
        .decrypt_event(&Raw::new(&latest_edit).unwrap().cast_unchecked(), None)
        .await
        .unwrap();
    assert!(expected_source.encryption_info().is_some());
    let page = session.list_threads(ROOM.to_string(), None).await.unwrap();
    assert_eq!(page.items[0].root.body, "Encrypted corrected root");
    let latest = page.items[0].latest.as_ref().unwrap();
    assert_eq!(latest.body, "Encrypted corrected reply");
    assert_eq!(
        latest.authenticity,
        super::super::presentation::event_authenticity(&expected_source, &room)
    );
    assert_eq!(latest.event_id, "$reply");
}

#[tokio::test]
async fn encrypted_thread_edits_wait_for_keys_without_exposing_fallback_content() {
    let originals = sender().await;
    let replacements = sender().await;
    let root = encrypt(&originals, message("$root", "Original root")).await;
    let latest = encrypt(&originals, message("$reply", "Original reply")).await;
    let root_edit = encrypt(&replacements, edit("$root-edit", "$root", "Recovered root")).await;
    let latest_edit = encrypt(
        &replacements,
        edit("$reply-edit", "$reply", "Recovered reply"),
    )
    .await;
    let fixture = Fixture::new(vec![with_latest(
        bundle(root, root_edit),
        bundle(latest, latest_edit),
    )]);
    let session = fixture.session().await;
    import_keys(&session, &originals).await;
    let page = session.list_threads(ROOM.to_string(), None).await.unwrap();
    assert_eq!(page.items[0].root.body, "Original root");
    assert_eq!(
        page.items[0].latest.as_ref().unwrap().body,
        "Original reply"
    );
    import_keys(&session, &replacements).await;
    let page = session.list_threads(ROOM.to_string(), None).await.unwrap();
    assert_eq!(page.items[0].root.body, "Recovered root");
    assert_eq!(
        page.items[0].latest.as_ref().unwrap().body,
        "Recovered reply"
    );
}

#[tokio::test]
async fn thread_directory_dates_latest_replies_by_their_own_time() {
    fn reply(id: &str, root: &str, time: u64) -> Value {
        let mut value = message(id, "Reply");
        value["origin_server_ts"] = json!(time);
        value["content"]["m.relates_to"] = json!({"rel_type": "m.thread", "event_id": root});
        value
    }
    fn root(id: &str, time: u64, latest: Value) -> Value {
        let mut value = message(id, "Root");
        value["origin_server_ts"] = json!(time);
        with_latest(value, latest)
    }
    // The older thread has the newer reply. A reply claiming a future time is
    // dated now, after its root, rather than first forever.
    let future = 9_999_999_999_999u64;
    let fixture = Fixture::new(vec![
        root("$new-root", 20, reply("$old-reply", "$new-root", 30)),
        root("$old-root", 11, reply("$new-reply", "$old-root", 50)),
        root(
            "$forged-root",
            5,
            reply("$forged-reply", "$forged-root", future),
        ),
    ]);
    let session = fixture.session().await;
    let page = session.list_threads(ROOM.to_string(), None).await.unwrap();
    let times: Vec<_> = page
        .items
        .iter()
        .map(|item| {
            (
                item.root.event_id.as_str(),
                item.root.timestamp_ms,
                item.latest.as_ref().unwrap().timestamp_ms,
            )
        })
        .collect();
    assert_eq!(times[0], ("$new-root", 20, 30));
    assert_eq!(times[1], ("$old-root", 11, 50));
    let (id, created, forged) = times[2];
    assert_eq!((id, created), ("$forged-root", 5));
    let now = u64::from(MilliSecondsSinceUnixEpoch::now().get()) as i64;
    assert!(forged > 5 && forged <= now && forged < future as i64);
}

#[tokio::test]
async fn replacement_thread_previews_keep_the_character_bound() {
    let fixture = Fixture::new(vec![]);
    let session = fixture.session().await;
    let room = session.room(ROOM).unwrap();
    let value = bundle(
        message("$root", "Original"),
        edit("$edit", "$root", &"é".repeat(600)),
    );
    let preview = thread_preview(&room, raw(&value)).await.unwrap();
    assert_eq!(preview.body, "é".repeat(500));
}

fn naming(id: &str, sender: &str, name: Value) -> Value {
    json!({"event_id": id, "sender": sender, "origin_server_ts": 1,
    "type": super::super::thread_names::TYPE, "content": {
        "name": name, "m.relates_to": {
            "rel_type": super::super::thread_names::TYPE, "event_id": "$root"
        }
    }})
}

#[tokio::test]
async fn thread_names_use_graph_order_ignore_unauthorized_and_honor_clears() {
    for clear in [json!("  "), json!(null), json!(42)] {
        let names = vec![
            naming("$intruder", "@intruder:localhost", json!("Spoof")),
            naming("$clear", SENDER, clear),
            naming("$old", SENDER, json!("Old name")),
        ];
        let fixture = Fixture::with_names(vec![], message("$root", "Original"), names);
        let session = fixture.session().await;
        let result = super::super::thread_names::resolve(
            &session.room(ROOM).unwrap(),
            EventId::parse("$root").unwrap().as_ref(),
        )
        .await
        .unwrap();
        assert_eq!(result.name, None);
        assert!(!result.can_rename);
    }
    let mut newest = naming("$new", SENDER, json!("  Current  name  "));
    newest["origin_server_ts"] = json!(1);
    let mut older = naming("$old", SENDER, json!("Older name"));
    older["origin_server_ts"] = json!(9999999999u64);
    let fixture = Fixture::with_names(vec![], message("$root", "Original"), vec![newest, older]);
    let session = fixture.session().await;
    let result = super::super::thread_names::resolve(
        &session.room(ROOM).unwrap(),
        EventId::parse("$root").unwrap().as_ref(),
    )
    .await
    .unwrap();
    assert_eq!(result.name.as_deref(), Some("Current  name"));
    assert!(
        session
            .set_thread_name(ROOM.into(), "$root".into(), "Unauthorized".into())
            .await
            .is_err()
    );
}

#[tokio::test]
async fn thread_names_decrypt_with_sdk_and_never_restore_older_name_on_missing_keys() {
    let machine = sender().await;
    let newest = encrypt_type(
        &machine,
        naming("$new", SENDER, json!("Encrypted name")),
        super::super::thread_names::TYPE,
    )
    .await;
    assert_eq!(
        newest["content"]["m.relates_to"]["rel_type"],
        super::super::thread_names::TYPE
    );
    assert!(!newest.to_string().contains("Encrypted name"));
    let fixture = Fixture::with_names(
        vec![],
        message("$root", "Original"),
        vec![newest.clone(), naming("$old", SENDER, json!("Old name"))],
    );
    let session = fixture.session().await;
    let room = session.room(ROOM).unwrap();
    let root = EventId::parse("$root").unwrap();
    assert!(
        super::super::thread_names::resolve(&room, &root)
            .await
            .is_err()
    );
    import_keys(&session, &machine).await;
    assert_eq!(
        super::super::thread_names::resolve(&room, &root)
            .await
            .unwrap()
            .name
            .as_deref(),
        Some("Encrypted name")
    );
    // Removing the outer relation cannot make an inner encrypted relationship valid.
    let mut without_relation = newest;
    without_relation["content"]
        .as_object_mut()
        .unwrap()
        .remove("m.relates_to");
    let fixture = Fixture::with_names(vec![], message("$root", "Original"), vec![without_relation]);
    let session = fixture.session().await;
    import_keys(&session, &machine).await;
    assert!(
        super::super::thread_names::resolve(&session.room(ROOM).unwrap(), &root)
            .await
            .unwrap()
            .name
            .is_none()
    );
}

#[tokio::test]
async fn thread_name_redaction_restores_previous_name_and_bundle_takes_priority() {
    let mut redacted = naming("$redacted", SENDER, json!("Removed"));
    redacted["unsigned"] = json!({"redacted_because": {}});
    let fixture = Fixture::with_names(
        vec![],
        message("$root", "Original"),
        vec![redacted, naming("$old", SENDER, json!("Previous"))],
    );
    let session = fixture.session().await;
    let root_id = EventId::parse("$root").unwrap();
    assert_eq!(
        super::super::thread_names::resolve(&session.room(ROOM).unwrap(), &root_id)
            .await
            .unwrap()
            .name
            .as_deref(),
        Some("Previous")
    );
    let mut root = message("$root", "Original");
    // Server bundles already checked permissions at event time.
    root["unsigned"] = json!({"m.relations": {super::super::thread_names::TYPE: {"latest_event": naming("$bundled", "@former-mod:localhost", json!("Bundled"))}}});
    let fixture = Fixture::with_names(vec![], root, vec![naming("$old", SENDER, json!("Stale"))]);
    let session = fixture.session().await;
    assert_eq!(
        super::super::thread_names::resolve(&session.room(ROOM).unwrap(), &root_id)
            .await
            .unwrap()
            .name
            .as_deref(),
        Some("Bundled")
    );
}

#[tokio::test]
async fn a_thread_without_synced_replies_loads_its_first_page_at_once() {
    let root = message("$root", "Root");
    let replies: Vec<Value> = (1..=3)
        .rev()
        .map(|n| {
            let mut reply = message(&format!("$reply{n}"), &format!("Reply {n}"));
            reply["origin_server_ts"] = json!(11 + n);
            reply["content"]["m.relates_to"] = json!({
                "rel_type": "m.thread", "event_id": "$root",
                "m.in_reply_to": {"event_id": "$root"}, "is_falling_back": true
            });
            reply
        })
        .collect();
    let relations = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let requests = relations.clone();
    let fixture = Fixture::serve(move |target| {
        if target.contains("/createRoom") {
            json!({"room_id": ROOM})
        } else if target.contains("/relations/") {
            requests.fetch_add(1, Ordering::SeqCst);
            json!({"chunk": replies})
        } else if target.contains("/event/") {
            root.clone()
        } else {
            json!({})
        }
    });
    let session = fixture.session().await;
    let room = session.room(ROOM).unwrap();
    // No sync has delivered this thread, so it has no pagination token.
    let timeline = session
        .open_thread_timeline(&room, "$root", None)
        .await
        .unwrap();
    let started = std::time::Instant::now();
    let reached_start = timeline.paginate_backwards(50).await.unwrap();
    let elapsed = started.elapsed();
    assert!(reached_start);
    assert_eq!(relations.load(Ordering::SeqCst), 1);
    // Nothing from sync can supply a thread's token, so the first page must
    // not wait for one.
    assert!(
        elapsed < Duration::from_secs(1),
        "first thread page took {elapsed:?}"
    );
    let bodies: Vec<String> = timeline
        .items()
        .await
        .iter()
        .filter_map(|item| item.as_event())
        .filter_map(|event| event.content().as_message().map(|m| m.body().to_owned()))
        .collect();
    assert_eq!(bodies, ["Root", "Reply 1", "Reply 2", "Reply 3"]);
}

#[tokio::test]
async fn the_warm_room_count_is_bounded_and_applies_to_live_rooms() {
    let fixture = Fixture::new(vec![]);
    let session = fixture.session().await;
    for rooms in [0, 65] {
        let error = session.set_warm_rooms(rooms).await.unwrap_err();
        assert_eq!(error.kind, CoreErrorKind::InvalidInput);
        assert!(!error.retryable);
    }
    assert_eq!(session.recent_timelines.lock().await.live_capacity(), 3);
    session.set_warm_rooms(20).await.unwrap();
    assert_eq!(session.recent_timelines.lock().await.live_capacity(), 20);
}

#[tokio::test]
async fn sent_actions_are_projected_as_emotes_and_text_is_not() {
    let fixture = Fixture::serve(|target| {
        if target.contains("/createRoom") {
            json!({"room_id": ROOM})
        } else if target.contains("/send/") {
            json!({"event_id": "$sent"})
        } else {
            json!({})
        }
    });
    let session = fixture.session().await;
    let room = session.room(ROOM).unwrap();
    let timeline = session.open_timeline(&room, None, None).await.unwrap();
    for body in ["/me waves", "/slap River", "Plain words"] {
        session
            .send_text(ROOM.to_owned(), body.to_owned())
            .await
            .unwrap();
    }
    let mut rows = Vec::new();
    for _ in 0..100 {
        rows = crate::api::presentation::map_window_for_user(
            timeline.items().await.iter().map(Arc::as_ref),
            session.client.user_id(),
        );
        if rows.len() >= 3 {
            break;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    let row = |body: &str| {
        rows.iter()
            .find(|row| row.body == body)
            .unwrap_or_else(|| panic!("no row {body}: {rows:?}"))
    };
    assert!(row("waves").emote);
    assert!(row("slaps River around a bit with a large trout").emote);
    assert!(!row("Plain words").emote);
}

#[tokio::test]
async fn a_thread_name_never_appears_in_the_conversation_while_or_after_sending() {
    let mut root = message("$root", "Launch");
    root["sender"] = json!("@reader:localhost");
    let sent = std::sync::atomic::AtomicUsize::new(0);
    let fixture = Fixture::serve(move |target| {
        if target.contains("/createRoom") {
            json!({"room_id": ROOM})
        } else if target.contains("/event/") {
            root.clone()
        } else if target.contains("/send/") {
            json!({"event_id": format!("$sent{}", sent.fetch_add(1, Ordering::SeqCst))})
        } else {
            json!({})
        }
    });
    let session = fixture.session().await;
    let room = session.room(ROOM).unwrap();
    let timeline = session.open_timeline(&room, None, None).await.unwrap();
    session
        .send_text(ROOM.to_owned(), "Before naming".to_owned())
        .await
        .unwrap();
    session
        .set_thread_name(
            ROOM.to_owned(),
            "$root".to_owned(),
            "Launch plan".to_owned(),
        )
        .await
        .unwrap();
    // The send queue's copy of the name has no raw JSON. The SDK drops the
    // server's copy of a custom event type, so the queue's copy is never
    // replaced and stays after sending. Check it at every stage.
    let mut saw_name = false;
    for _ in 0..200 {
        let items = timeline.items().await;
        let name = items.iter().filter_map(|item| item.as_event()).find(|event| {
            event
                .content()
                .as_msglike()
                .is_some_and(|msg| matches!(&msg.kind, matrix_sdk_ui::timeline::MsgLikeKind::Other(other) if other.event_type().to_string() == super::super::thread_names::TYPE))
        });
        saw_name |= name.is_some();
        let rows = crate::api::presentation::map_window_for_user(
            items.iter().map(Arc::as_ref),
            session.client.user_id(),
        );
        assert!(
            rows.iter().all(|row| row.body == "Before naming"),
            "the conversation shows the name event: {rows:?}"
        );
        if name.is_some_and(|event| {
            matches!(
                event.send_state(),
                Some(matrix_sdk_ui::timeline::EventSendState::Sent { .. })
            )
        }) {
            break;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    assert!(saw_name, "the name was never queued in the timeline");
}

#[tokio::test]
async fn one_request_pages_a_thread_whose_server_pages_hold_one_reply_each() {
    const REPLIES: usize = 30;
    let root = message("$root", "Root");
    let relations = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let requests = relations.clone();
    // Newest first, as `/relations` pages backwards: each page holds one reply
    // and four reactions to it.
    let page = move |k: usize| {
        let n = REPLIES - k;
        let mut chunk = Vec::new();
        for j in 0..4 {
            chunk.push(json!({
                "type": "m.reaction", "room_id": ROOM, "event_id": format!("$react{n}-{j}"),
                "sender": format!("@peer{j}:localhost"), "origin_server_ts": 1000 + n * 10 + j,
                "content": {"m.relates_to": {
                    "rel_type": "m.annotation", "event_id": format!("$reply{n}"), "key": "👍"
                }}
            }));
        }
        let mut reply = message(&format!("$reply{n}"), &format!("Reply {n}"));
        reply["origin_server_ts"] = json!(1000 + n * 10);
        reply["content"]["m.relates_to"] = json!({
            "rel_type": "m.thread", "event_id": "$root",
            "m.in_reply_to": {"event_id": "$root"}, "is_falling_back": true
        });
        chunk.push(reply);
        if k + 1 < REPLIES {
            json!({"chunk": chunk, "next_batch": format!("p{}", k + 1)})
        } else {
            json!({"chunk": chunk})
        }
    };
    let fixture = Fixture::serve(move |target| {
        if target.contains("/createRoom") {
            json!({"room_id": ROOM})
        } else if target.contains("/relations/") {
            requests.fetch_add(1, Ordering::SeqCst);
            let k = target
                .split(['?', '&'])
                .find_map(|part| part.strip_prefix("from=p"))
                .map_or(0, |k| k.parse().unwrap());
            page(k)
        } else if target.contains("/event/") {
            root.clone()
        } else {
            json!({})
        }
    });
    let session = fixture.session().await;
    let room = session.room(ROOM).unwrap();
    let timeline = session
        .open_thread_timeline(&room, "$root", None)
        .await
        .unwrap();
    session
        .activate_for_test(7, timeline.clone(), Some("$root".to_owned()))
        .await;
    // Each SDK step brings one reply; a single request shows them all.
    assert!(session.load_earlier(7).await.unwrap());
    let bodies: Vec<String> = timeline
        .items()
        .await
        .iter()
        .filter_map(|item| item.as_event())
        .filter_map(|event| event.content().as_message().map(|m| m.body().to_owned()))
        .collect();
    assert_eq!(bodies.len(), REPLIES + 1, "{bodies:?}");
    assert_eq!(bodies[0], "Root");
    assert_eq!(relations.load(Ordering::SeqCst), REPLIES);
}
