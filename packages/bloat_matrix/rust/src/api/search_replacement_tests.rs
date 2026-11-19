//! Replacement precedence, including the actual SDK pagination/SQLite ingress.
#[path = "search_index_tests.rs"]
mod index_tests;
use super::*;
use matrix_sdk::{
    Client, ThreadingSupport,
    authentication::{SessionTokens, matrix::MatrixSession},
    config::{RequestConfig, SyncSettings},
    deserialized_responses::{
        AlgorithmInfo, EncryptionInfo, UnableToDecryptInfo, UnableToDecryptReason,
        VerificationLevel, VerificationState,
    },
    ruma::{UserId, api::MatrixVersion, event_id, room_id, serde::Raw, user_id},
};
use serde_json::json;
use std::{
    collections::BTreeMap,
    io::{Read, Write},
    net::{TcpListener, TcpStream},
    sync::{
        Arc,
        atomic::{AtomicBool, AtomicUsize, Ordering},
    },
};

fn room() -> &'static RoomId {
    room_id!("!room:test")
}

fn message(id: &str, timestamp: u64, body: &str) -> Value {
    json!({
        "type": "m.room.message", "event_id": id, "sender": "@peer:test",
        "origin_server_ts": timestamp, "content": {"msgtype": "m.text", "body": body}
    })
}

fn edit(id: &str, timestamp: u64, body: &str) -> Value {
    let mut value = message(id, timestamp, "* fallback must not be searchable");
    value["content"]["m.new_content"] = json!({"msgtype": "m.text", "body": body});
    value["content"]["m.relates_to"] = json!({"rel_type": "m.replace", "event_id": "$root"});
    value
}

fn event(value: &Value) -> TimelineEvent {
    TimelineEvent::from_plaintext(Raw::new(value).unwrap().cast_unchecked())
}

fn bundle(original: &Value, replacement: &Value) -> Value {
    let mut value = original.clone();
    value["unsigned"]["m.relations"]["m.replace"] = replacement.clone();
    value
}

fn selected(original: &Value, edits: &[Value]) -> (String, String) {
    let (body, source) = current_body_and_source(
        &event(original),
        &edits.iter().map(event).collect::<Vec<_>>(),
        room(),
    )
    .unwrap();
    (body, source.event_id().unwrap().to_string())
}

#[test]
fn bundled_and_direct_edits_share_one_order_independent_of_cache_order() {
    let original = message("$root", 1, "Original apple");
    for (bundled_time, direct_time, expected) in [(40, 30, "bundle"), (30, 40, "direct")] {
        let root = bundle(&original, &edit("$bundle", bundled_time, "bundle pear"));
        let direct = edit("$direct", direct_time, "direct apricot");
        let oldest = edit("$zz-oldest", 20, "oldest lemon");
        for edits in [
            vec![direct.clone(), oldest.clone()],
            vec![oldest.clone(), direct.clone()],
        ] {
            let (body, id) = selected(&root, &edits);
            assert_eq!(id, format!("${expected}"));
            assert_eq!(
                body,
                if expected == "bundle" {
                    "bundle pear"
                } else {
                    "direct apricot"
                }
            );
        }
    }
}

#[test]
fn equal_timestamp_edits_use_the_lexicographically_greatest_event_id() {
    let original = message("$root", 1, "Original apple");
    let first = edit("$a", 20, "first");
    let last = edit("$z", 20, "last");
    assert_eq!(
        selected(&bundle(&original, &first), std::slice::from_ref(&last)),
        ("last".into(), "$z".into())
    );
    assert_eq!(
        selected(&bundle(&original, &last), std::slice::from_ref(&first)),
        ("last".into(), "$z".into())
    );
    for edits in [vec![first.clone(), last.clone()], vec![last, first]] {
        assert_eq!(selected(&original, &edits), ("last".into(), "$z".into()));
    }
}

#[test]
fn replacement_order_uses_raw_timestamps_without_an_original_time_floor() {
    let original = bundle(
        &message("$root", 1000, "Original apple"),
        &edit("$bundle", 30, "bundled pear"),
    );
    let direct = TimelineEvent::from_plaintext_with_max_timestamp(
        Raw::new(&edit("$direct", 40, "direct apricot"))
            .unwrap()
            .cast_unchecked(),
        MilliSecondsSinceUnixEpoch(1u32.into()),
    );
    assert_eq!(direct.timestamp().unwrap().0, 1u32.into());
    let (body, source) = current_body_and_source(&event(&original), &[direct], room()).unwrap();
    assert_eq!(body, "direct apricot");
    assert_eq!(source.event_id().unwrap(), event_id!("$direct"));
}

#[test]
fn invalid_newer_edits_do_not_reserve_the_winning_order() {
    let original = message("$root", 1, "Original apple");
    let valid = edit("$valid", 20, "Valid pear");
    let base = edit("$invalid", 30, "Invalid apricot");
    let mut cases = Vec::new();
    for (name, pointer, value) in [
        ("sender", "/sender", json!("@other:test")),
        ("target", "/content/m.relates_to/event_id", json!("$other")),
        ("type", "/type", json!("m.sticker")),
        (
            "malformed content",
            "/content/m.new_content",
            json!({"body": "Invalid"}),
        ),
        ("invalid body", "/content/m.new_content/body", json!(false)),
        ("negative timestamp", "/origin_server_ts", json!(-1)),
        ("string timestamp", "/origin_server_ts", json!("30")),
        (
            "overflow timestamp",
            "/origin_server_ts",
            json!(9_007_199_254_740_992u64),
        ),
        ("invalid ID", "/event_id", json!("not-an-event-id")),
    ] {
        let mut invalid = base.clone();
        *invalid.pointer_mut(pointer).unwrap() = value;
        cases.push((name, invalid));
    }
    for field in ["origin_server_ts", "event_id"] {
        let mut invalid = base.clone();
        invalid.as_object_mut().unwrap().remove(field);
        cases.push((field, invalid));
    }
    let mut no_new_content = base.clone();
    no_new_content["content"]
        .as_object_mut()
        .unwrap()
        .remove("m.new_content");
    cases.push(("missing new content", no_new_content));
    let mut wrong_room = base.clone();
    wrong_room["room_id"] = json!("!other:test");
    cases.push(("room", wrong_room));
    let mut state = base;
    state["state_key"] = json!("");
    cases.push(("state event", state));
    for (name, invalid) in cases {
        for (bundled, direct) in [(&valid, &invalid), (&invalid, &valid)] {
            assert_eq!(
                selected(&bundle(&original, bundled), std::slice::from_ref(direct)),
                ("Valid pear".into(), "$valid".into()),
                "{name}",
            );
        }
    }
}

#[test]
fn redacted_direct_copy_suppresses_stale_bundle_even_without_a_timestamp() {
    let mut original = bundle(
        &message("$root", 1, "Original apple"),
        &edit("$bundle", 30, "Removed pear"),
    );
    let older = edit("$older", 20, "Surviving apricot");
    for retained_content in [false, true] {
        let mut redacted = edit("$bundle", 30, "Removed pear");
        redacted.as_object_mut().unwrap().remove("origin_server_ts");
        if retained_content {
            redacted["unsigned"]["redacted_because"] = json!({"event_id": "$redaction"});
        } else {
            redacted["content"] = json!({});
        }
        assert_eq!(
            selected(&original, &[older.clone(), redacted]),
            ("Surviving apricot".into(), "$older".into()),
        );
    }
    original["unsigned"]["redacted_because"] = json!({"event_id": "$root-redaction"});
    assert!(current_body(&event(&original), &[event(&older)], room()).is_none());
}

#[test]
fn newest_nontext_edit_removes_old_searchable_text() {
    let original = message("$root", 1, "Original apple");
    let mut media = edit("$media", 30, "picture");
    media["content"]["m.new_content"] = json!({
        "msgtype": "m.image", "body": "picture", "url": "mxc://test/image"
    });
    let older = edit("$older", 20, "Superseded apricot");
    for (bundled, direct) in [(&media, &older), (&older, &media)] {
        assert!(
            current_body(
                &event(&bundle(&original, bundled)),
                &[event(direct)],
                room()
            )
            .is_none()
        );
    }
    assert_eq!(
        selected(
            &bundle(&original, &media),
            &[edit("$newest", 40, "Restored pear")]
        ),
        ("Restored pear".into(), "$newest".into()),
    );
}

fn encryption_info(state: VerificationState) -> Arc<EncryptionInfo> {
    Arc::new(EncryptionInfo {
        sender: UserId::parse("@peer:test").unwrap(),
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

fn decrypted(
    value: &Value,
    state: VerificationState,
    bundled: Option<UnsignedDecryptionResult>,
) -> TimelineEvent {
    TimelineEvent::from_decrypted(
        DecryptedRoomEvent {
            event: Raw::new(value).unwrap().cast_unchecked(),
            encryption_info: encryption_info(state),
            unsigned_encryption_info: bundled
                .map(|info| BTreeMap::from([(UnsignedEventLocation::RelationsReplace, info)])),
        },
        None,
    )
}

#[test]
fn selected_edit_carries_its_own_authenticity_and_direct_duplicates_refresh_it() {
    let violation = VerificationState::Unverified(VerificationLevel::VerificationViolation);
    let bundled = edit("$bundle", 30, "Bundled pear");
    let original = decrypted(
        &bundle(&message("$root", 1, "Original apple"), &bundled),
        VerificationState::Verified,
        Some(UnsignedDecryptionResult::Decrypted(encryption_info(
            violation.clone(),
        ))),
    );
    for (direct, expected_id, expected_state) in [
        (edit("$direct", 20, "Older apricot"), "$bundle", violation),
        (
            edit("$direct", 40, "Newer apricot"),
            "$direct",
            VerificationState::Verified,
        ),
        (bundled, "$bundle", VerificationState::Verified),
    ] {
        let direct = decrypted(&direct, VerificationState::Verified, None);
        let (_, source) = current_body_and_source(&original, &[direct], room()).unwrap();
        assert_eq!(source.event_id().unwrap().as_str(), expected_id);
        assert_eq!(
            source.encryption_info().unwrap().verification_state,
            expected_state
        );
    }
}

#[test]
fn undecryptable_and_plaintext_downgrade_edits_do_not_replace_valid_content() {
    let ciphertext = json!({
        "type": "m.room.encrypted", "event_id": "$missing", "sender": "@peer:test",
        "origin_server_ts": 50, "content": {"algorithm": "m.megolm.v1.aes-sha2"}
    });
    let utd = UnableToDecryptInfo {
        session_id: Some("missing-fixture-session".into()),
        reason: UnableToDecryptReason::Unknown,
    };
    let original = decrypted(
        &bundle(&message("$root", 1, "Original apple"), &ciphertext),
        VerificationState::Verified,
        Some(UnsignedDecryptionResult::UnableToDecrypt(utd.clone())),
    );
    let valid = decrypted(
        &edit("$valid", 20, "Valid pear"),
        VerificationState::Verified,
        None,
    );
    let downgrade = event(&edit("$downgrade", 40, "Untrusted apricot"));
    let missing = TimelineEvent::from_utd(Raw::new(&ciphertext).unwrap().cast_unchecked(), utd);
    let (body, source) =
        current_body_and_source(&original, &[valid, downgrade, missing], room()).unwrap();
    assert_eq!(body, "Valid pear");
    assert_eq!(source.event_id().unwrap(), event_id!("$valid"));
    assert_eq!(
        source.encryption_info().unwrap().verification_state,
        VerificationState::Verified
    );
}

struct Fixture {
    origin: String,
    stop: Arc<AtomicBool>,
    messages_requests: Arc<AtomicUsize>,
    worker: Option<std::thread::JoinHandle<()>>,
}

impl Fixture {
    fn new(direct_time: u64, bundled_time: u64) -> Self {
        let mut original = message("$root", 2, "Original apple");
        original["content"]["m.relates_to"] = json!({
            "rel_type": "m.thread", "event_id": "$thread", "is_falling_back": true,
            "m.in_reply_to": {"event_id": "$thread"}
        });
        let direct = edit("$direct", direct_time, "Cached apricot");
        let bundled = edit("$bundle", bundled_time, "Bundled pear");
        let mut thread = message("$thread", 1, "Thread starter");
        thread["unsigned"]["m.relations"]["m.thread"] = json!({
            "latest_event": bundle(&original, &bundled), "count": 1,
            "current_user_participated": false
        });
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        listener.set_nonblocking(true).unwrap();
        let origin = format!("http://{}", listener.local_addr().unwrap());
        let stop = Arc::new(AtomicBool::new(false));
        let stopping = stop.clone();
        let messages_requests = Arc::new(AtomicUsize::new(0));
        let served_messages = messages_requests.clone();
        let worker = std::thread::spawn(move || {
            while !stopping.load(Ordering::SeqCst) {
                let (mut socket, _) = match listener.accept() {
                    Ok(value) => value,
                    Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => {
                        std::thread::sleep(Duration::from_millis(2));
                        continue;
                    }
                    Err(error) => panic!("Search fixture accept failed: {error}"),
                };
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
                let (status, body) = if path.ends_with("/sync") {
                    (
                        200,
                        json!({
                            "next_batch": "n1", "rooms": {"join": {"!room:test": {
                                "state": {"events": [
                                    {"type": "m.room.create", "event_id": "$create", "sender": "@me:test",
                                     "state_key": "", "origin_server_ts": 0,
                                     "content": {"creator": "@me:test", "room_version": "10"}},
                                    {"type": "m.room.member", "event_id": "$member", "sender": "@me:test",
                                     "state_key": "@me:test", "origin_server_ts": 0,
                                     "content": {"membership": "join"}}
                                ]},
                                "timeline": {"events": [original, direct], "limited": false, "prev_batch": "p0"},
                                "summary": {"m.joined_member_count": 1}
                            }}}
                        }),
                    )
                } else if path.contains("/context/") {
                    (
                        200,
                        json!({
                            "event": message("$visited", 21, "Only opened by permalink"),
                            "events_before": [message("$seen", 20, "Stale context copy")],
                            "events_after": [message("$neighbor", 22, "Visited neighbor")],
                            "state": [],
                        }),
                    )
                } else if path.ends_with("/messages") {
                    served_messages.fetch_add(1, Ordering::SeqCst);
                    (200, json!({"start": "p0", "chunk": [thread], "state": []}))
                } else if path.ends_with("/keys/upload") {
                    (
                        200,
                        json!({"one_time_key_counts": {"signed_curve25519": 50}}),
                    )
                } else if path.ends_with("/keys/query") {
                    (200, json!({"device_keys": {}, "failures": {}}))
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
            messages_requests,
            worker: Some(worker),
        }
    }

    async fn session(&self, store: &std::path::Path) -> ChatSession {
        let client = Client::builder()
            .homeserver_url(&self.origin)
            .server_versions([MatrixVersion::V1_15])
            .with_threading_support(ThreadingSupport::Enabled {
                with_subscriptions: false,
            })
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
                Some("synthetic-search-store-secret-at-least-32-bytes"),
            )
            .build()
            .await
            .unwrap();
        client
            .restore_session(MatrixSession {
                meta: matrix_sdk::SessionMeta {
                    user_id: user_id!("@me:test").to_owned(),
                    device_id: "SEARCH".into(),
                },
                tokens: SessionTokens {
                    access_token: "synthetic-search-token".into(),
                    refresh_token: None,
                },
            })
            .await
            .unwrap();
        // Feed the real sync response through the SDK cache handler once and
        // await all of it. Room persistence precedes thread persistence, so
        // seeing an event in the room alone is not a complete ingestion fence.
        assert!(!client.event_cache().has_subscribed());
        let response = client.sync_once(SyncSettings::default()).await.unwrap();
        let session = ChatSession::from_client(client).await.unwrap();
        session
            .client
            .event_cache()
            .handle_room_updates(response.rooms)
            .await
            .unwrap();
        session
    }
}

impl Drop for Fixture {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::SeqCst);
        if let Some(worker) = self.worker.take() {
            let result = worker.join();
            if !std::thread::panicking() {
                result.expect("Search fixture worker failed");
            }
        }
    }
}

fn request_path(socket: &mut TcpStream) -> Option<String> {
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
                .nth(1)?
                .split('?')
                .next()
                .map(str::to_owned);
        }
    }
    None
}

#[tokio::test]
async fn search_resolves_paginated_bundled_and_cached_direct_edits_from_sqlite() {
    for (direct_time, bundled_time, current, stale, body) in [
        (30, 40, "pear", "apricot", "Bundled pear"),
        (40, 30, "apricot", "pear", "Cached apricot"),
    ] {
        let fixture = Fixture::new(direct_time, bundled_time);
        let store = tempfile::tempdir().unwrap();
        let session = fixture.session(store.path()).await;
        let (cache, _owner) = session.client.event_cache().room(room()).await.unwrap();
        assert!(
            cache
                .find_event(event_id!("$direct"))
                .await
                .unwrap()
                .is_some()
        );
        // A single pass may load only a stored chunk. Traverse the full small
        // fixture so the historical thread starter actually arrives over HTTP.
        let paginated = cache.pagination().run_backwards_until(10).await.unwrap();
        assert!(paginated.reached_start);
        assert!(
            paginated
                .events
                .iter()
                .any(|event| event.event_id() == Some(event_id!("$thread")))
        );
        assert_eq!(fixture.messages_requests.load(Ordering::SeqCst), 1);
        let (persisted, edits) = cache
            .find_event_with_relations(event_id!("$root"), Some(vec![RelationType::Replacement]))
            .await
            .unwrap()
            .unwrap();
        let json: Value = serde_json::from_str(persisted.raw().json().get()).unwrap();
        assert_eq!(
            json["unsigned"]["m.relations"]["m.replace"]["event_id"],
            "$bundle"
        );
        assert_eq!(edits.len(), 1);
        assert_eq!(edits[0].event_id().unwrap(), event_id!("$direct"));

        // Exercise the real stored-chunk candidate scan and final relation
        // resolution, not just the isolated body helper.
        let found = session
            .scan_cached_messages(current, Some(room()))
            .await
            .unwrap();
        assert_eq!(found.results.len(), 1);
        assert_eq!(found.results[0].body, body);
        assert_eq!(found.results[0].event_id, "$root");
        assert_eq!(found.results[0].sender_id, "@peer:test");
        assert!(
            session
                .scan_cached_messages(stale, Some(room()))
                .await
                .unwrap()
                .results
                .is_empty()
        );
    }
}
