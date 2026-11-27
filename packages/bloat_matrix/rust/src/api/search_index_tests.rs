//! Product regressions using the real protected SDK SQLite store and encrypted
//! index; the opt-in large corpus test measures Release, not debug latency.
use super::*;
use matrix_sdk::{
    linked_chunk::{ChunkContent, ChunkIdentifier, LinkedChunkId, Position, Update},
    local_search::{LocalSearchIndex, LocalSearchSnapshot},
};
use std::{collections::HashSet, time::Instant};

async fn client(fixture: &Fixture, path: &std::path::Path, initial: bool) -> Client {
    let client = Client::builder()
        .homeserver_url(&fixture.origin)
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
            path,
            Some("synthetic-search-store-secret-at-least-32-bytes"),
        )
        .build()
        .await
        .unwrap();
    client
        .restore_session(MatrixSession {
            meta: matrix_sdk::SessionMeta {
                user_id: user_id!("@me:test").to_owned(),
                device_id: "INDEX".into(),
            },
            tokens: SessionTokens {
                access_token: "synthetic-search-token".into(),
                refresh_token: None,
            },
        })
        .await
        .unwrap();
    if initial {
        client.sync_once(SyncSettings::default()).await.unwrap();
    }
    client.event_cache().subscribe().unwrap();
    client
}
async fn seed(client: &Client, count: usize) {
    let lock = client.event_cache_store().lock().await.unwrap();
    let store = lock.as_clean().unwrap();
    store
        .handle_linked_chunk_updates(LinkedChunkId::Room(room()), vec![Update::Clear])
        .await
        .unwrap();
    let mut updates = Vec::new();
    for (chunk, start) in (0..count).step_by(128).enumerate() {
        let id = ChunkIdentifier::new(chunk as u64);
        updates.push(Update::NewItemsChunk {
            previous: (chunk > 0).then(|| ChunkIdentifier::new(chunk as u64 - 1)),
            new: id,
            next: None,
        });
        updates.push(Update::PushItems {at:Position::new(id,0),items:(start..(start+128).min(count)).map(|index| {
            let marker=if index%73_050==100 {format!(" year{}-unique",index/73_050)} else {String::new()};
            let sparse=if index%10_000==0 {" sparsepattern"} else {""};
            event(&message(&format!("$scale{index:09}"),1_636_761_600_000+index as u64*432_000,
                &format!("Daily commonneedle status message {index}. We discussed the application release, reviewed changes, and updated the plan for the next iteration.{marker}{sparse}")))
        }).collect()});
        if updates.len() >= 40 || start + 128 >= count {
            store
                .handle_linked_chunk_updates(
                    LinkedChunkId::Room(room()),
                    std::mem::take(&mut updates),
                )
                .await
                .unwrap();
        }
    }
}
async fn prepared(client: &Client) -> LocalSearchIndex {
    let index = client.local_search_index().unwrap();
    while index.catch_up_batch().await.unwrap().pending_events != 0 {}
    index
}
fn drain(snapshot: &mut LocalSearchSnapshot) -> Vec<String> {
    let mut ids = Vec::new();
    loop {
        let page = snapshot.next_page(37).unwrap();
        ids.extend(
            page.messages
                .iter()
                .map(|message| message.event.event_id().unwrap().to_string()),
        );
        if !page.has_more {
            break;
        }
    }
    ids
}
async fn save(client: &Client, value: &Value) {
    let lock = client.event_cache_store().lock().await.unwrap();
    lock.as_clean()
        .unwrap()
        .save_event(room(), event(value))
        .await
        .unwrap();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn background_index_reports_backlog_and_wakes_for_committed_events() {
    let fixture = Fixture::new(30, 40);
    let directory = tempfile::tempdir().unwrap();
    let client = client(&fixture, directory.path(), true).await;
    seed(&client, 1200).await;
    let index = client.local_search_index().unwrap();
    // Discard the pre-start cue. Startup must inspect the durable outbox.
    index.change_notifier().notified().await;
    let session = Arc::new(ChatSession::from_client(client.clone()).await.unwrap());
    let mut status = session.search_status.subscribe();
    let owner = session.clone();
    let worker = tokio::spawn(async move { owner.maintain_search_index().await });
    tokio::time::timeout(Duration::from_secs(25), async {
        status
            .wait_for(|s| *s == SearchIndexStatus::Indexing)
            .await
            .unwrap();
        status
            .wait_for(|s| *s == SearchIndexStatus::Ready)
            .await
            .unwrap();
    })
    .await
    .unwrap();

    // The reader only takes snapshots. It cannot do foreground catch-up.
    save(&client, &message("$live", 1000, "fresh trout")).await;
    tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            let mut snapshot = index
                .snapshot_newest(vec![room().to_owned()], "fresh trout".into())
                .await
                .unwrap();
            if drain(&mut snapshot) == ["$live"] {
                break;
            }
            tokio::time::sleep(Duration::from_millis(25)).await;
        }
    })
    .await
    .expect("a committed message should wake the idle worker");
    session.stop.cancel();
    worker.await.unwrap();
    session.shutdown().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn remote_focused_history_is_searchable_after_restart_without_overwriting_sync() {
    let fixture = Fixture::new(30, 40);
    let directory = tempfile::tempdir().unwrap();
    let first = client(&fixture, directory.path(), true).await;
    save(&first, &message("$seen", 20, "Current sync copy")).await;
    let session = ChatSession::from_client(first.clone()).await.unwrap();
    let timeline = session
        .open_timeline(&first.get_room(room()).unwrap(), Some("$visited"), None)
        .await
        .unwrap();
    session.shutdown().await;
    // A still-live timeline and SQLite handle must not lock out the new owner.
    let restored = client(&fixture, directory.path(), false).await;
    let index = prepared(&restored).await;
    for (query, expected) in [
        ("Only opened by permalink", Some("$visited")),
        ("Visited neighbor", Some("$neighbor")),
        ("Current sync copy", Some("$seen")),
        ("Stale context copy", None),
    ] {
        let mut snapshot = index
            .snapshot_newest(vec![room().to_owned()], query.into())
            .await
            .unwrap();
        assert_eq!(
            drain(&mut snapshot),
            expected.into_iter().collect::<Vec<_>>()
        );
    }
    drop(timeline);
}

#[tokio::test]
async fn focused_timeline_chunk_counts_follow_committed_event_updates() {
    let fixture = Fixture::new(30, 40);
    let directory = tempfile::tempdir().unwrap();
    let client = client(&fixture, directory.path(), true).await;
    seed(&client, 260).await;
    let lock = client.event_cache_store().lock().await.unwrap();
    let store = lock.as_clean().unwrap();
    let counts = || async {
        store
            .load_all_chunks_metadata(LinkedChunkId::Room(room()))
            .await
            .unwrap()
            .into_iter()
            .map(|chunk| chunk.num_items)
            .collect::<Vec<_>>()
    };
    let id = ChunkIdentifier::new;
    let position = |chunk, index| Position::new(id(chunk), index);
    assert_eq!(counts().await, [128, 128, 4]);
    store
        .handle_linked_chunk_updates(
            LinkedChunkId::Room(room()),
            vec![
                Update::RemoveItem {
                    at: position(0, 37),
                },
                Update::DetachLastItems { at: position(1, 5) },
                Update::RemoveChunk(id(2)),
            ],
        )
        .await
        .unwrap();
    assert_eq!(counts().await, [127, 5]);
    // Creating an existing chunk fails after the deletion in the same transaction.
    let rejected = store
        .handle_linked_chunk_updates(
            LinkedChunkId::Room(room()),
            vec![
                Update::RemoveItem { at: position(0, 3) },
                Update::NewItemsChunk {
                    previous: None,
                    new: id(0),
                    next: None,
                },
            ],
        )
        .await;
    assert!(rejected.is_err());
    assert_eq!(counts().await, [127, 5]);
    store
        .handle_linked_chunk_updates(LinkedChunkId::Room(room()), vec![Update::Clear])
        .await
        .unwrap();
    assert!(counts().await.is_empty());
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn paged_index_covers_all_matches_and_pins_order_during_updates() {
    let fixture = Fixture::new(30, 40);
    let directory = tempfile::tempdir().unwrap();
    let client = client(&fixture, directory.path(), true).await;
    seed(&client, 321).await;
    let index = prepared(&client).await;
    let mut snapshot = index
        .snapshot_newest(vec![room().to_owned()], "commonneedle".into())
        .await
        .unwrap();
    let first = snapshot.next_page(100).unwrap();
    assert_eq!(first.messages.len(), 100);
    assert!(first.has_more);
    let revision = index.change_revision().await.unwrap();
    // Ciphertext changes on every save; semantic equality and relinking must
    // not invalidate an open result view in an otherwise active conversation.
    for _ in 0..5 {
        let lock = client.event_cache_store().lock().await.unwrap();
        lock.as_clean()
            .unwrap()
            .save_event(room(), first.messages[0].event.clone())
            .await
            .unwrap();
    }
    assert_eq!(index.change_revision().await.unwrap(), revision);
    save(
        &client,
        &message("$newest", 9_000_000_000_000, "commonneedle newly arrived"),
    )
    .await;
    assert_eq!(index.change_revision().await.unwrap(), revision);
    let _ = prepared(&client).await;
    let mut ids: Vec<String> = first
        .messages
        .iter()
        .map(|message| message.event.event_id().unwrap().to_string())
        .collect();
    ids.extend(drain(&mut snapshot));
    assert_eq!(ids.len(), 321);
    assert_eq!(ids.iter().collect::<HashSet<_>>().len(), 321);
    assert_eq!(ids.first().unwrap(), "$scale000000320");
    assert_eq!(ids.last().unwrap(), "$scale000000000");
    assert!(!ids.iter().any(|id| id == "$newest"));
    let mut refreshed = index
        .snapshot_newest(vec![room().to_owned()], "commonneedle".into())
        .await
        .unwrap();
    assert_eq!(drain(&mut refreshed).len(), 322);
    let mut ascending = index
        .snapshot_oldest(vec![room().to_owned()])
        .await
        .unwrap();
    let mut exported = ascending
        .next_page(32)
        .unwrap()
        .messages
        .into_iter()
        .map(|message| message.event.event_id().unwrap().to_string())
        .collect::<Vec<_>>();
    save(
        &client,
        &message(
            "$after-export",
            9_000_000_000_001,
            "arrived after export began",
        ),
    )
    .await;
    let _ = prepared(&client).await;
    loop {
        let page = ascending.next_page(32).unwrap();
        assert!(page.messages.len() <= 32);
        exported.extend(
            page.messages
                .iter()
                .map(|message| message.event.event_id().unwrap().to_string()),
        );
        if !page.has_more {
            break;
        }
    }
    assert_eq!(
        exported.iter().collect::<HashSet<_>>().len(),
        exported.len()
    );
    assert_eq!(
        exported
            .iter()
            .filter(|id| id.starts_with("$scale"))
            .count(),
        321
    );
    assert!(!exported.iter().any(|id| id == "$after-export"));
    assert_eq!(exported.last().unwrap(), "$newest");
    assert!(
        exported
            .iter()
            .position(|id| id == "$scale000000000")
            .unwrap()
            < exported
                .iter()
                .position(|id| id == "$scale000000320")
                .unwrap()
    );
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn thread_scope_is_applied_before_result_pagination() {
    let fixture = Fixture::new(30, 40);
    let directory = tempfile::tempdir().unwrap();
    let client = client(&fixture, directory.path(), true).await;
    seed(&client, 321).await;
    save(&client, &message("$scoped-root", 1, "commonneedle")).await;
    let mut reply = message("$scoped-reply", 2, "commonneedle");
    reply["content"]["m.relates_to"] = json!({"rel_type":"m.thread", "event_id":"$scoped-root"});
    save(&client, &reply).await;
    let index = prepared(&client).await;
    let mut snapshot = index
        .snapshot_newest(vec![room().to_owned()], "commonneedle".into())
        .await
        .unwrap()
        .in_thread(event_id!("$scoped-root").to_owned());
    let page = snapshot.next_page(3).unwrap();
    assert_eq!(
        page.messages
            .iter()
            .map(|m| m.event.event_id().unwrap().to_string())
            .collect::<Vec<_>>(),
        ["$scoped-reply", "$scoped-root"]
    );
    assert!(!page.has_more);
}

// The backlog makes a search publish a progress batch during catch-up, so a
// rejected request that offers nothing to its sink did no index work.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn thread_search_rejects_missing_room_and_invalid_root_before_catch_up() {
    let fixture = Fixture::new(30, 40);
    let directory = tempfile::tempdir().unwrap();
    let client = client(&fixture, directory.path(), true).await;
    seed(&client, 1200).await;
    let session = ChatSession::from_client(client).await.unwrap();
    for (scope, root, message) in [
        (None, "$scoped-root", "Thread search requires a room."),
        (None, "not-an-event-id", "Thread search requires a room."),
        (Some(room()), "not-an-event-id", "Invalid thread root."),
        (Some(room()), "", "Invalid thread root."),
    ] {
        let (sink, offered) = crate::ffi::refusing_sink();
        let error = session
            .search_cached_messages(
                "commonneedle".into(),
                scope.map(|id| id.to_string()),
                false,
                Some(root.into()),
                sink,
            )
            .await
            .unwrap_err();
        assert_eq!(
            (error.kind, error.message.as_str(), error.retryable),
            (CoreErrorKind::InvalidInput, message, false),
            "{root:?}"
        );
        assert!(!offered.is_cancelled(), "{root:?} published a batch");
    }
    // The same backlog does publish progress for a valid thread request.
    let (sink, offered) = crate::ffi::refusing_sink();
    session
        .search_cached_messages(
            "commonneedle".into(),
            Some(room().to_string()),
            false,
            Some("$scoped-root".into()),
            sink,
        )
        .await
        .unwrap();
    assert!(offered.is_cancelled());
    session.shutdown().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn threads_malformed_edits_redactions_and_disk_only_decryption_are_indexed() {
    let fixture = Fixture::new(30, 40);
    let directory = tempfile::tempdir().unwrap();
    let client = client(&fixture, directory.path(), true).await;
    let mut malformed = edit("$malformed", 2, "poisonneedle");
    malformed["content"]["m.relates_to"]["event_id"] = json!("not-an-event-id");
    save(&client, &malformed).await;
    let mut invalid_sender = message("$invalid-sender", 2, "malformed-original-needle");
    invalid_sender["sender"] = json!("not-a-user-id");
    save(&client, &invalid_sender).await;
    let mut wrong_room = message("$wrong-room", 2, "malformed-original-needle");
    wrong_room["room_id"] = json!("!different:test");
    save(&client, &wrong_room).await;
    let mut reply = message("$threadreply", 3, "threadonlyneedle");
    reply["content"]["m.relates_to"] = json!({"rel_type":"m.thread","event_id":"$root"});
    {
        let lock = client.event_cache_store().lock().await.unwrap();
        lock.as_clean()
            .unwrap()
            .handle_linked_chunk_updates(
                LinkedChunkId::Thread(room(), event_id!("$root")),
                vec![
                    Update::NewItemsChunk {
                        previous: None,
                        new: ChunkIdentifier::new(0),
                        next: None,
                    },
                    Update::PushItems {
                        at: Position::new(ChunkIdentifier::new(0), 0),
                        items: vec![event(&reply)],
                    },
                ],
            )
            .await
            .unwrap();
    }
    let index = prepared(&client).await;
    assert!(
        drain(
            &mut index
                .snapshot_newest(vec![room().to_owned()], "malformed-original-needle".into())
                .await
                .unwrap()
        )
        .is_empty()
    );
    assert_eq!(
        drain(
            &mut index
                .snapshot_newest(vec![room().to_owned()], "threadonlyneedle".into())
                .await
                .unwrap()
        ),
        vec!["$threadreply"]
    );
    assert!(
        drain(
            &mut index
                .snapshot_newest(vec![room().to_owned()], "poisonneedle".into())
                .await
                .unwrap()
        )
        .is_empty()
    );
    let mut encrypted = message("$late", 5, "");
    encrypted["type"] = json!("m.room.encrypted");
    encrypted["content"] = json!({"algorithm":"m.megolm.v1.aes-sha2","session_id":"fixture","ciphertext":"fixture","sender_key":"fixture","device_id":"FIXTURE"});
    save(&client, &encrypted).await;
    let _ = prepared(&client).await;
    let revision = index.change_revision().await.unwrap();
    save(&client, &message("$late", 5, "latedecryptionneedle")).await;
    assert!(index.change_revision().await.unwrap() > revision);
    save(&client, &message("$root", 1, "originalneedle")).await;
    let replacement = edit("$replacement", 50, "updatedneedle");
    save(&client, &replacement).await;
    let _ = prepared(&client).await;
    assert_eq!(
        drain(
            &mut index
                .snapshot_newest(vec![room().to_owned()], "updatedneedle".into())
                .await
                .unwrap()
        ),
        vec!["$root"]
    );
    let mut redacted = replacement;
    redacted["content"] = json!({});
    redacted["unsigned"] = json!({"redacted_because":{"event_id":"$redaction"}});
    save(&client, &redacted).await;
    let _ = prepared(&client).await;
    assert!(
        drain(
            &mut index
                .snapshot_newest(vec![room().to_owned()], "updatedneedle".into())
                .await
                .unwrap()
        )
        .is_empty()
    );
    let bundled = edit("$bundled-redaction", 60, "bundleneedle");
    save(
        &client,
        &bundle(&message("$root", 1, "originalneedle"), &bundled),
    )
    .await;
    save(&client, &bundled).await;
    let _ = prepared(&client).await;
    assert_eq!(
        drain(
            &mut index
                .snapshot_newest(vec![room().to_owned()], "bundleneedle".into())
                .await
                .unwrap()
        ),
        vec!["$root"]
    );
    let mut redacted_bundle = bundled;
    redacted_bundle["content"] = json!({});
    redacted_bundle["unsigned"] = json!({"redacted_because":{"event_id":"$erase-bundle"}});
    save(&client, &redacted_bundle).await;
    let _ = prepared(&client).await;
    assert!(
        drain(
            &mut index
                .snapshot_newest(vec![room().to_owned()], "bundleneedle".into())
                .await
                .unwrap()
        )
        .is_empty()
    );
    assert_eq!(
        drain(
            &mut index
                .snapshot_newest(vec![room().to_owned()], "latedecryptionneedle".into())
                .await
                .unwrap()
        ),
        vec!["$late"]
    );
    // Invalidation forgets topology; locally fetched protected history remains.
    client.event_cache().clear_all_rooms().await.unwrap();
    let _ = prepared(&client).await;
    assert_eq!(
        drain(
            &mut index
                .snapshot_newest(vec![room().to_owned()], "threadonlyneedle".into())
                .await
                .unwrap()
        ),
        vec!["$threadreply"]
    );
    let mut ignored = index
        .clone()
        .excluding_senders(vec!["@peer:test".into()])
        .snapshot_oldest(vec![room().to_owned()])
        .await
        .unwrap();
    assert!(drain(&mut ignored).is_empty());
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn damaged_metadata_and_keys_rebuild_from_retained_history() {
    // "*.ext" damages a segment file, whose name is generated.
    for file in [
        "seshat-index.key",
        "meta.json",
        ".managed.json",
        "*.store",
        "*.idx",
    ] {
        check_damaged_index(file).await;
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn forgetting_a_room_removes_index_entries_even_when_room_is_no_longer_known() {
    let fixture = Fixture::new(30, 40);
    let directory = tempfile::tempdir().unwrap();
    let client = client(&fixture, directory.path(), true).await;
    save(&client, &message("$gone", 100, "forgottenneedle")).await;
    let original = prepared(&client).await;
    assert_eq!(
        drain(
            &mut original
                .snapshot_newest(vec![room().to_owned()], "forgottenneedle".into())
                .await
                .unwrap()
        ),
        ["$gone"]
    );
    let lock = client.event_cache_store().lock().await.unwrap();
    lock.as_clean()
        .unwrap()
        .clear_all_events(Some(room()))
        .await
        .unwrap();
    drop(lock);
    let unknown = client
        .local_thread_store()
        .unwrap()
        .local_search_index(Vec::new());
    while unknown.catch_up_batch().await.unwrap().pending_events > 0 {}
    assert!(
        drain(
            &mut original
                .snapshot_newest(vec![room().to_owned()], "forgottenneedle".into())
                .await
                .unwrap()
        )
        .is_empty()
    );
}

async fn check_damaged_index(file: &str) {
    let fixture = Fixture::new(30, 40);
    let directory = tempfile::tempdir().unwrap();
    let first = client(&fixture, directory.path(), true).await;
    save(
        &first,
        &message("$retained", 1200, "retained search message"),
    )
    .await;
    drop(prepared(&first).await);
    let session = ChatSession::from_client(first).await.unwrap();
    session.shutdown().await;
    drop(session);
    let index_directory = directory.path().join("local-message-search-v5");
    let key = match file.strip_prefix('*') {
        Some(extension) => std::fs::read_dir(&index_directory)
            .unwrap()
            .map(|entry| entry.unwrap().path())
            .find(|path| path.to_string_lossy().ends_with(extension))
            .unwrap_or_else(|| panic!("no {extension} segment file")),
        None => index_directory.join(file),
    };
    assert!(key.is_file());
    std::fs::write(key, []).unwrap();
    let restored = client(&fixture, directory.path(), false).await;
    let index = restored.local_search_index().unwrap();
    assert!(index.catch_up_batch().await.is_err());
    assert!(!std::fs::read_dir(directory.path()).unwrap().any(|entry| {
        entry
            .unwrap()
            .file_name()
            .to_string_lossy()
            .contains(".damaged-")
    }));
    let index = prepared(&restored).await;
    let mut hits = index
        .snapshot_newest(vec![room().to_owned()], "retained search message".into())
        .await
        .unwrap();
    assert_eq!(drain(&mut hits), ["$retained"]);
}

async fn restore_and_rebuild_index(directory: &std::path::Path) {
    let fixture = Fixture::new(30, 40);
    let first = client(&fixture, directory, true).await;
    seed(&first, 2400).await;
    let index = first.local_search_index().unwrap();
    let progress = index.catch_up_batch().await.unwrap();
    assert!(progress.pending_events > 0);
    assert!(progress.indexed_events <= 1024);
    let mut old_reader = index
        .snapshot_oldest(vec![room().to_owned()])
        .await
        .unwrap();
    let old_index = index;
    let session = ChatSession::from_client(first).await.unwrap();
    session.shutdown().await;
    drop(session);
    let restored = client(&fixture, directory, false).await;
    assert!(old_index.catch_up_batch().await.is_err());
    assert!(
        old_reader.next_page(1).is_err(),
        "shutdown releases even a retained snapshot"
    );
    drop(old_index);
    let index = prepared(&restored).await;
    let mut snapshot = index
        .snapshot_newest(vec![room().to_owned()], "commonneedle".into())
        .await
        .unwrap();
    assert_eq!(drain(&mut snapshot).len(), 2400);
    drop(snapshot);
    drop(index);
    let session = ChatSession::from_client(restored).await.unwrap();
    session.shutdown().await;
    drop(session);
    std::fs::remove_dir_all(directory.join("local-message-search-v5")).unwrap();
    let rebuilt = client(&fixture, directory, false).await;
    let index = prepared(&rebuilt).await;
    assert_eq!(
        drain(
            &mut index
                .snapshot_newest(vec![room().to_owned()], "commonneedle".into())
                .await
                .unwrap()
        )
        .len(),
        2400
    );
    drop(index);
    rebuilt.close_local_search().await;
}

#[test]
fn initial_index_resumes_after_restore_and_rebuilds_missing_derived_data() {
    let directory = tempfile::tempdir().unwrap();
    // Finish SDK background tasks before reading every persisted byte. Windows
    // enforces SQLite's byte-range locks even on a separate read-only handle.
    tokio::runtime::Builder::new_multi_thread()
        .worker_threads(4)
        .enable_all()
        .build()
        .unwrap()
        .block_on(restore_and_rebuild_index(directory.path()));
    fn check_tree(path: &std::path::Path) {
        for entry in std::fs::read_dir(path).unwrap() {
            let path = entry.unwrap().path();
            if path.is_dir() {
                check_tree(&path);
            } else {
                let data = std::fs::read(&path).unwrap();
                assert!(
                    !data
                        .windows(b"commonneedle".len())
                        .any(|window| window == b"commonneedle"),
                    "plaintext in {}",
                    path.display()
                );
            }
        }
    }
    check_tree(directory.path());
}

// A room member can send an event the SDK keeps as raw JSON but cannot read
// back from the store: nested deeper than serde_json's 128 levels, or holding
// a number such as 1e999. The store must accept it with every event written
// in the same transaction, keep its chunk loadable, and index its neighbours.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn events_the_sdk_cannot_read_back_keep_their_batch_and_chunk_usable() {
    let fixture = Fixture::new(30, 40);
    let directory = tempfile::tempdir().unwrap();
    let client = client(&fixture, directory.path(), true).await;
    let raw = |json: String| {
        TimelineEvent::from_plaintext(Raw::from_json(
            serde_json::value::RawValue::from_string(json).unwrap(),
        ))
    };
    let mut events = vec![event(&message("$before", 1, "neighbour heron"))];
    // Cross the limit one level at a time, once as a custom event and once as
    // a text message carrying the nesting in an extra field. The stored form
    // nests an event three levels deeper and the search document one more.
    for depth in 100..=132 {
        let nested = format!("{}{{}}{}", "{\"a\":".repeat(depth), "}".repeat(depth));
        events.push(raw(format!(
            r#"{{"type":"org.example.custom","event_id":"$custom{depth}","sender":"@peer:test","origin_server_ts":2,"content":{nested}}}"#
        )));
        events.push(raw(format!(
            r#"{{"type":"m.room.message","event_id":"$text{depth}","sender":"@peer:test","origin_server_ts":2,"content":{{"msgtype":"m.text","body":"sweep plover","x":{nested}}}}}"#
        )));
    }
    events.push(raw(concat!(
        r#"{"type":"m.room.message","event_id":"$number","sender":"@peer:test","#,
        r#""origin_server_ts":3,"content":{"msgtype":"m.text","body":"outofrange","n":1e999}}"#
    )
    .into()));
    // `unsigned` can bundle another sender's event, such as an edit. The
    // message that carries it must keep its own text.
    events.push(raw(format!(
        r#"{{"type":"m.room.message","event_id":"$bundled","sender":"@peer:test","origin_server_ts":3,"content":{{"msgtype":"m.text","body":"kept osprey"}},"unsigned":{}{{}}{}}}"#,
        "{\"a\":".repeat(130),
        "}".repeat(130)
    )));
    events.push(event(&message("$after", 4, "neighbour egret")));
    {
        let lock = client.event_cache_store().lock().await.unwrap();
        let store = lock.as_clean().unwrap();
        let chunk = ChunkIdentifier::new(0);
        store
            .handle_linked_chunk_updates(
                LinkedChunkId::Room(room()),
                vec![
                    Update::Clear,
                    Update::NewItemsChunk {
                        previous: None,
                        new: chunk,
                        next: None,
                    },
                    Update::PushItems {
                        at: Position::new(chunk, 0),
                        items: events.clone(),
                    },
                ],
            )
            .await
            .unwrap();
        // The load the event cache performs when a room is opened.
        let (last, _) = store
            .load_last_chunk(LinkedChunkId::Room(room()))
            .await
            .unwrap();
        let ChunkContent::Items(stored) = last.unwrap().content else {
            panic!("the stored chunk holds events");
        };
        assert_eq!(
            stored
                .iter()
                .map(TimelineEvent::event_id)
                .collect::<Vec<_>>(),
            events
                .iter()
                .map(TimelineEvent::event_id)
                .collect::<Vec<_>>()
        );
        let mut kept = Vec::new();
        for (original, stored) in events.iter().zip(&stored) {
            let id = stored.event_id().unwrap().to_string();
            let json: Value = serde_json::from_str(stored.raw().json().get()).unwrap();
            // The SDK's reader re-orders keys, so compare values, not text.
            if serde_json::from_str::<Value>(original.raw().json().get()).ok() == Some(json.clone())
            {
                kept.push(id);
            } else if id == "$bundled" {
                assert_eq!(json["content"]["body"], "kept osprey");
                assert!(json.get("unsigned").is_none());
            } else {
                assert_eq!(json["content"], json!({}), "{id}");
                assert_eq!(json["sender"], "@peer:test", "{id}");
                assert_eq!(
                    json["type"].as_str(),
                    original
                        .raw()
                        .get_field::<String>("type")
                        .unwrap()
                        .as_deref(),
                    "{id}"
                );
            }
        }
        for id in ["$before", "$custom100", "$text100", "$after"] {
            assert!(kept.iter().any(|kept| kept == id), "{id} was reduced");
        }
        for id in ["$custom132", "$text132", "$number", "$bundled"] {
            assert!(!kept.iter().any(|kept| kept == id), "{id} was kept");
        }
    }
    let index = prepared(&client).await;
    for (query, expected) in [
        ("heron", vec!["$before"]),
        ("egret", vec!["$after"]),
        ("osprey", vec!["$bundled"]),
        ("outofrange", vec![]),
    ] {
        let mut snapshot = index
            .snapshot_newest(vec![room().to_owned()], query.into())
            .await
            .unwrap();
        assert_eq!(drain(&mut snapshot), expected, "{query}");
    }
    // Every indexed message near the limit can be read back out of the index.
    let mut snapshot = index
        .snapshot_newest(vec![room().to_owned()], "plover".into())
        .await
        .unwrap();
    let found = drain(&mut snapshot);
    assert!(found.iter().any(|id| id == "$text100"));
    assert!(!found.iter().any(|id| id == "$text132"));
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "large protected SQLite corpus; run explicitly with --release"]
#[allow(clippy::assertions_on_constants)] // Reject accidental debug benchmark execution.
async fn five_year_encrypted_index_release_scale() {
    assert!(
        !cfg!(debug_assertions),
        "Performance evidence must use --release"
    );
    let count = std::env::var("BLOAT_SEARCH_SCALE_EVENTS")
        .ok()
        .and_then(|value| value.parse::<usize>().ok())
        .unwrap_or(365_250);
    let fixture = Fixture::new(30, 40);
    let reused = std::env::var_os("BLOAT_SEARCH_SCALE_FIXTURE").map(std::path::PathBuf::from);
    let directory = reused.is_none().then(|| tempfile::tempdir().unwrap());
    let path = reused
        .as_deref()
        .unwrap_or_else(|| directory.as_ref().unwrap().path());
    if reused.is_some() {
        assert_eq!(
            std::fs::read_to_string(path.join("SYNTHETIC_SEARCH_FIXTURE"))
                .unwrap()
                .trim(),
            "synthetic-search-store-secret-at-least-32-bytes",
            "Only an explicitly marked synthetic fixture may be reused"
        );
    }
    let first = client(&fixture, path, reused.is_none()).await;
    let start = Instant::now();
    if reused.is_none() {
        seed(&first, count).await;
    }
    eprintln!(
        "SEARCH_SCALE seed events={count} ms={}",
        start.elapsed().as_millis()
    );
    let start = Instant::now();
    let index = prepared(&first).await;
    eprintln!(
        "SEARCH_SCALE index events={count} ms={}",
        start.elapsed().as_millis()
    );
    for year in 0..5 {
        let start = Instant::now();
        let mut snapshot = index
            .snapshot_newest(vec![room().to_owned()], format!("year{year}-unique"))
            .await
            .unwrap();
        let ids = drain(&mut snapshot);
        assert_eq!(ids, vec![format!("$scale{:09}", year * 73_050 + 100)]);
        eprintln!(
            "SEARCH_SCALE warm year={year} ms={}",
            start.elapsed().as_millis()
        );
    }
    let start = Instant::now();
    let sparse = drain(
        &mut index
            .snapshot_newest(vec![room().to_owned()], "sparsepattern".into())
            .await
            .unwrap(),
    );
    assert_eq!(sparse.len(), count.div_ceil(10_000));
    eprintln!(
        "SEARCH_SCALE sparse hits={} ms={}",
        sparse.len(),
        start.elapsed().as_millis()
    );
    let start = Instant::now();
    let mut ignored = index
        .clone()
        .excluding_senders(
            std::iter::once("@peer:test".to_owned())
                .chain((0..4096).map(|number| format!("@ignored{number}:test")))
                .collect(),
        )
        .snapshot_newest(vec![room().to_owned()], "commonneedle".into())
        .await
        .unwrap();
    let ignored_page = ignored.next_page(100).unwrap();
    assert!(ignored_page.messages.is_empty());
    assert!(!ignored_page.has_more);
    eprintln!(
        "SEARCH_SCALE ignored_senders=4097 ignored_hits={count} remaining=0 ms={}",
        start.elapsed().as_millis()
    );
    drop(ignored);
    let start = Instant::now();
    let mut common = index
        .snapshot_newest(vec![room().to_owned()], "commonneedle".into())
        .await
        .unwrap();
    let page = common.next_page(100).unwrap();
    assert_eq!(page.messages.len(), 100);
    eprintln!(
        "SEARCH_SCALE first_page hits=100 ms={}",
        start.elapsed().as_millis()
    );
    let start = Instant::now();
    let mut total = 100;
    while common
        .next_page(1024)
        .map(|page| {
            total += page.messages.len();
            page.has_more
        })
        .unwrap()
    {}
    assert_eq!(total, count);
    eprintln!(
        "SEARCH_SCALE all_pages hits={total} ms={}",
        start.elapsed().as_millis()
    );
    drop(common);
    let start = Instant::now();
    let mut export = index
        .snapshot_oldest(vec![room().to_owned()])
        .await
        .unwrap();
    let mut exported = 0;
    loop {
        let page = export.next_page(32).unwrap();
        assert!(page.messages.len() <= 32);
        for message in page.messages {
            let id = message.event.event_id().unwrap();
            if id.as_str().starts_with("$scale") {
                assert_eq!(id.as_str(), format!("$scale{exported:09}"));
                exported += 1;
            }
        }
        if !page.has_more {
            break;
        }
    }
    assert_eq!(exported, count);
    eprintln!(
        "SEARCH_SCALE export page_size=32 hits={exported} ms={}",
        start.elapsed().as_millis()
    );
    drop(export);
    drop(index);
    let session = ChatSession::from_client(first).await.unwrap();
    session.shutdown().await;
    drop(session);
    let restored = client(&fixture, path, false).await;
    let start = Instant::now();
    let index = prepared(&restored).await;
    eprintln!("SEARCH_SCALE cold_open ms={}", start.elapsed().as_millis());
    for query in ["year0-unique", "nomatch-uniquetext", "commonneedle"] {
        let start = Instant::now();
        let mut snapshot = index
            .snapshot_newest(vec![room().to_owned()], query.into())
            .await
            .unwrap();
        let page = snapshot.next_page(100).unwrap();
        assert_eq!(
            page.messages.len(),
            if query == "year0-unique" {
                1
            } else if query == "commonneedle" {
                100
            } else {
                0
            }
        );
        eprintln!(
            "SEARCH_SCALE cold query={query} first_page={} ms={}",
            page.messages.len(),
            start.elapsed().as_millis()
        );
    }
}
