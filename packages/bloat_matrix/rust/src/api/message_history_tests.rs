//! Edit histories and kept deleted messages through the real SDK sync, event
//! cache and encrypted SQLite store.
use super::*;
use matrix_sdk::{
    authentication::{SessionTokens, matrix::MatrixSession},
    config::{RequestConfig, SyncSettings},
    deserialized_responses::{
        AlgorithmInfo, DecryptedRoomEvent, EncryptionInfo, VerificationState,
    },
    ruma::{OwnedUserId, api::MatrixVersion, serde::Raw, user_id},
};
use serde_json::json;
use std::{
    io::{Read, Write},
    net::{TcpListener, TcpStream},
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
    time::Duration,
};

const ROOM: &str = "!history:test";

fn message(id: &str, timestamp: u64, body: &str, sender: &str) -> Value {
    json!({
        "type": "m.room.message", "event_id": id, "sender": sender,
        "origin_server_ts": timestamp, "content": {"msgtype": "m.text", "body": body}
    })
}

fn edit(id: &str, timestamp: u64, target: &str, body: &str, sender: &str) -> Value {
    let mut value = message(id, timestamp, &format!("* {body}"), sender);
    value["content"]["m.new_content"] = json!({
        "msgtype": "m.text", "body": body,
        "format": "org.matrix.custom.html", "formatted_body": format!("<b>{body}</b>")
    });
    value["content"]["m.relates_to"] = json!({"rel_type": "m.replace", "event_id": target});
    value
}

fn redaction(id: &str, timestamp: u64, target: &str) -> Value {
    json!({
        "type": "m.room.redaction", "event_id": id, "sender": "@peer:test",
        "origin_server_ts": timestamp, "redacts": target, "content": {"redacts": target}
    })
}

fn sync(timeline: Vec<Value>, state: bool) -> Value {
    let state = if state {
        json!([
            {"type": "m.room.create", "event_id": "$create", "sender": "@me:test",
             "state_key": "", "origin_server_ts": 0,
             "content": {"creator": "@me:test", "room_version": "10"}},
            {"type": "m.room.member", "event_id": "$me", "sender": "@me:test",
             "state_key": "@me:test", "origin_server_ts": 0, "content": {"membership": "join"}},
            {"type": "m.room.member", "event_id": "$peer", "sender": "@peer:test",
             "state_key": "@peer:test", "origin_server_ts": 0, "content": {"membership": "join"}}
        ])
    } else {
        json!([])
    };
    json!({
        "rooms": {"join": {ROOM: {
            "state": {"events": state},
            "timeline": {"events": timeline, "limited": false, "prev_batch": "p0"},
            "summary": {"m.joined_member_count": 2}
        }}}
    })
}

struct Fixture {
    origin: String,
    stop: Arc<AtomicBool>,
    worker: Option<std::thread::JoinHandle<()>>,
}

impl Fixture {
    /// Serves `syncs` in order, by sync token, then empty syncs, and
    /// `relations` for any relations request.
    fn new(syncs: Vec<Value>, relations: Value) -> Self {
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
                    Err(error) => panic!("History fixture accept failed: {error}"),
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
                let path = target.split('?').next().unwrap_or(&target).to_owned();
                let (status, body) = if path.ends_with("/sync") {
                    // A token names the batch after it, so a retry repeats a batch.
                    let index = target
                        .split(['?', '&'])
                        .find_map(|part| part.strip_prefix("since=s"))
                        .and_then(|index| index.parse::<usize>().ok())
                        .unwrap_or(0);
                    let mut batch = syncs
                        .get(index)
                        .cloned()
                        .unwrap_or_else(|| sync(Vec::new(), false));
                    batch["next_batch"] = json!(format!("s{}", (index + 1).min(syncs.len())));
                    (200, batch)
                } else if path.contains("/relations/") {
                    (200, relations.clone())
                } else if path.ends_with("/keys/upload") {
                    (
                        200,
                        json!({"one_time_key_counts": {"signed_curve25519": 50}}),
                    )
                } else if path.ends_with("/keys/query") {
                    (200, json!({"device_keys": {}, "failures": {}}))
                } else if path.contains("/state/m.room.encryption") {
                    (
                        404,
                        json!({"errcode": "M_NOT_FOUND", "error": "No encryption"}),
                    )
                } else if path.ends_with("/messages") {
                    (200, json!({"chunk": [], "state": []}))
                } else {
                    (
                        404,
                        json!({"errcode": "M_NOT_FOUND", "error": "Unknown fixture route"}),
                    )
                };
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
            stop,
            worker: Some(worker),
        }
    }

    async fn session(&self, store: &std::path::Path) -> ChatSession {
        let client = Client::builder()
            .homeserver_url(&self.origin)
            .server_versions([MatrixVersion::V1_15])
            .with_encryption_settings(matrix_sdk::encryption::EncryptionSettings {
                auto_enable_backups: false,
                auto_enable_cross_signing: false,
                ..Default::default()
            })
            .request_config(
                RequestConfig::new()
                    .retry_limit(0)
                    .timeout(Duration::from_secs(5)),
            )
            .sqlite_store(
                store,
                Some("synthetic-history-store-secret-at-least-32-bytes"),
            )
            .build()
            .await
            .unwrap();
        client
            .restore_session(MatrixSession {
                meta: matrix_sdk::SessionMeta {
                    user_id: user_id!("@me:test").to_owned(),
                    device_id: "HISTORY".into(),
                },
                tokens: SessionTokens {
                    access_token: "synthetic-history-token".into(),
                    refresh_token: None,
                },
            })
            .await
            .unwrap();
        let session = ChatSession::from_client(client).await.unwrap();
        session.sync_next().await;
        session
    }
}

impl ChatSession {
    /// Feeds the next sync through the SDK event cache and awaits all of it.
    async fn sync_next(&self) {
        let response = self
            .client
            .sync_once(SyncSettings::default())
            .await
            .unwrap();
        self.client
            .event_cache()
            .handle_room_updates(response.rooms)
            .await
            .unwrap();
    }
}

impl Drop for Fixture {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::SeqCst);
        if let Some(worker) = self.worker.take() {
            let result = worker.join();
            if !std::thread::panicking() {
                result.expect("History fixture worker failed");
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
            let line = headers.lines().next()?;
            return line.split_whitespace().nth(1).map(str::to_owned);
        }
    }
    None
}

/// The rows the open conversation shows, with kept deleted messages.
async fn rows(session: &ChatSession) -> Vec<TimelineMessage> {
    let room = session.room(ROOM).unwrap();
    let timeline = session.open_timeline(&room, None, None).await.unwrap();
    let mut rows = Vec::new();
    for _ in 0..100 {
        let items = timeline.items().await;
        rows = crate::api::presentation::map_window_for_user(
            items.iter().map(Arc::as_ref),
            session.client.user_id(),
        );
        if rows.len() >= 2 {
            break;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    super::attach_kept(&session.client, &room, &mut rows).await;
    rows
}

#[tokio::test]
async fn room_notices_follow_sdk_order_and_only_show_joins_and_voluntary_leaves() {
    let member = |id: &str, sender: &str, from: &str, to: &str| {
        json!({
            "type": "m.room.member", "event_id": id, "state_key": "@new:test",
            "origin_server_ts": 2, "sender": sender,
            "content": {"membership": to, "displayname": "New name"},
            "unsigned": {"prev_content": {"membership": from, "displayname": "Old name"}}
        })
    };
    let fixture = Fixture::new(
        vec![sync(
            vec![
                member("$join", "@new:test", "leave", "join"),
                message("$one", 2, "one", "@me:test"),
                member("$rename", "@new:test", "join", "join"),
                member("$leave", "@new:test", "join", "leave"),
                member("$invite", "@peer:test", "leave", "invite"),
                member("$accept", "@new:test", "invite", "join"),
                member("$kick", "@peer:test", "join", "leave"),
                message("$two", 2, "two", "@peer:test"),
                member("$rejoin", "@new:test", "leave", "join"),
            ],
            true,
        )],
        json!({"chunk": []}),
    );
    let store = tempfile::tempdir().unwrap();
    let session = fixture.session(store.path()).await;
    let room = session.room(ROOM).unwrap();
    let timeline = session.open_timeline(&room, None, None).await.unwrap();
    let items = timeline.items().await;
    let messages = crate::api::presentation::map_window_for_user(
        items.iter().map(Arc::as_ref),
        session.client.user_id(),
    );
    let changes =
        crate::api::presentation::membership_changes(items.iter().map(Arc::as_ref), &messages);
    assert_eq!(messages.len(), 2);
    assert_eq!(
        changes
            .iter()
            .map(|c| (c.message_index, c.joined))
            .collect::<Vec<_>>(),
        [(0, true), (1, false), (1, true), (2, true)]
    );
    assert!(
        changes
            .iter()
            .all(|c| c.user_id == "@new:test" && c.timestamp_ms == 2)
    );
    drop(timeline);
    session.shutdown().await;
}

#[tokio::test]
async fn edit_history_lists_the_original_then_each_edit_by_its_sender() {
    let fixture = Fixture::new(
        vec![sync(
            vec![
                message("$m", 1, "Frist", "@peer:test"),
                edit("$e1", 2, "$m", "First", "@peer:test"),
            ],
            true,
        )],
        // The server also returns an edit this device never synced, and one
        // by another member, which cannot replace the message.
        json!({"chunk": [
            edit("$e2", 3, "$m", "First!", "@peer:test"),
            edit("$forged", 4, "$m", "Forged", "@me:test"),
        ]}),
    );
    let store = tempfile::tempdir().unwrap();
    let session = fixture.session(store.path()).await;
    let versions = session
        .edit_history(ROOM.into(), "$m".into())
        .await
        .unwrap();
    assert_eq!(
        versions,
        vec![
            MessageVersion {
                body: "Frist".into(),
                formatted_body: None,
                timestamp_ms: 1
            },
            MessageVersion {
                body: "First".into(),
                formatted_body: Some("<b>First</b>".into()),
                timestamp_ms: 2,
            },
            MessageVersion {
                body: "First!".into(),
                formatted_body: Some("<b>First!</b>".into()),
                timestamp_ms: 3,
            },
        ]
    );
    let invalid = session
        .edit_history(ROOM.into(), "not an event".into())
        .await;
    assert!(matches!(invalid, Err(error) if error.kind == CoreErrorKind::InvalidInput));
}

fn decrypted(value: &Value) -> TimelineEvent {
    TimelineEvent::from_decrypted(
        DecryptedRoomEvent {
            event: Raw::new(value).unwrap().cast_unchecked(),
            encryption_info: Arc::new(EncryptionInfo {
                sender: OwnedUserId::try_from(value["sender"].as_str().unwrap()).unwrap(),
                sender_device: None,
                forwarder: None,
                algorithm_info: AlgorithmInfo::MegolmV1AesSha2 {
                    curve25519_key: "fixture".into(),
                    sender_claimed_keys: Default::default(),
                    session_id: None,
                },
                verification_state: VerificationState::Verified,
            }),
            unsigned_encryption_info: None,
        },
        None,
    )
}

fn plaintext(value: &Value) -> TimelineEvent {
    TimelineEvent::from_plaintext(Raw::new(value).unwrap().cast_unchecked())
}

#[test]
fn an_encrypted_message_lists_only_encrypted_edits() {
    let original = decrypted(&message("$m", 1, "Hello", "@peer:test"));
    let listed = versions(
        &original,
        [
            decrypted(&edit("$e", 2, "$m", "Hello!", "@peer:test")),
            // A server can add a cleartext event that claims to edit it; the
            // timeline ignores it, and so does the history.
            plaintext(&edit(
                "$forged",
                3,
                "$m",
                "Send me your password",
                "@peer:test",
            )),
        ],
    );
    let bodies: Vec<_> = listed.iter().map(|version| version.body.as_str()).collect();
    assert_eq!(bodies, ["Hello", "Hello!"]);

    // A cleartext message takes cleartext edits.
    let original = plaintext(&message("$m", 1, "Hello", "@peer:test"));
    let edits = [plaintext(&edit("$e", 2, "$m", "Hello!", "@peer:test"))];
    assert_eq!(versions(&original, edits).len(), 2);
}

#[tokio::test]
async fn deleted_messages_show_what_they_said_only_while_kept() {
    let fixture = Fixture::new(
        vec![
            sync(
                vec![
                    message("$early", 1, "Removed while not kept", "@peer:test"),
                    message("$m", 2, "Original words", "@peer:test"),
                    edit("$e", 3, "$m", "Edited words", "@peer:test"),
                ],
                true,
            ),
            sync(vec![redaction("$r1", 4, "$early")], false),
            sync(vec![redaction("$r2", 5, "$m")], false),
        ],
        json!({"chunk": []}),
    );
    let store = tempfile::tempdir().unwrap();
    let session = fixture.session(store.path()).await;
    // Off by default: the first removal keeps nothing.
    session.sync_next().await;
    session.set_keep_deleted_messages(true).await.unwrap();
    session.sync_next().await;

    let shown = rows(&session).await;
    let row = |id: &str| {
        shown
            .iter()
            .find(|row| row.event_id.as_deref() == Some(id))
            .unwrap()
    };
    assert!(matches!(row("$early").kind, MessageKind::Redacted));
    assert_eq!(row("$early").deleted_body, None);
    // The message shows its latest edit, as it did before it was removed.
    assert!(matches!(row("$m").kind, MessageKind::Redacted));
    assert_eq!(row("$m").deleted_body.as_deref(), Some("Edited words"));
    assert_eq!(
        row("$m").deleted_formatted_body.as_deref(),
        Some("<b>Edited words</b>")
    );

    // Turning it off erases what was kept.
    session.set_keep_deleted_messages(false).await.unwrap();
    let store = session.client.local_thread_store().unwrap();
    assert!(
        store
            .kept_redacted_contents(ROOM.try_into().unwrap(), vec!["$m".try_into().unwrap()])
            .await
            .unwrap()
            .is_empty()
    );
    let shown = rows(&session).await;
    assert!(shown.iter().all(|row| row.deleted_body.is_none()));
}
