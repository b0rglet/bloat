//! Actual adapter/SDK leave checks with a server-accepted send whose reply is held.
use super::*;
use matrix_sdk::{
    authentication::{SessionTokens, matrix::MatrixSession},
    config::RequestConfig,
    ruma::{api::MatrixVersion, room_id, user_id},
};
use serde_json::json;
use std::{io::Write, net::TcpListener, sync::atomic::AtomicUsize, time::Instant};

const ROOM: &str = "!leave:localhost";

#[derive(Default)]
struct State {
    accepted: AtomicBool,
    release_send: AtomicBool,
    allow_redaction: AtomicBool,
    redactions: AtomicUsize,
    leaves: AtomicUsize,
    hold_leave: AtomicBool,
    stop: AtomicBool,
}

struct Server {
    origin: String,
    state: Arc<State>,
    worker: Option<std::thread::JoinHandle<()>>,
}

impl Server {
    fn new() -> Self {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        listener.set_nonblocking(true).unwrap();
        let origin = format!("http://{}", listener.local_addr().unwrap());
        let state = Arc::new(State::default());
        let shared = state.clone();
        let worker = std::thread::spawn(move || {
            let mut requests = Vec::new();
            while !shared.stop.load(Ordering::SeqCst) {
                let (mut socket, _) = match listener.accept() {
                    Ok(value) => value,
                    Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => {
                        std::thread::sleep(Duration::from_millis(2));
                        continue;
                    }
                    Err(error) => panic!("leave fixture accept failed: {error}"),
                };
                socket.set_nonblocking(false).unwrap();
                let state = shared.clone();
                requests.push(std::thread::spawn(move || {
                    let request = super::tests::receive_http_request(&mut socket);
                    let text = String::from_utf8_lossy(&request);
                    let path = text
                        .lines()
                        .next()
                        .unwrap()
                        .split_whitespace()
                        .nth(1)
                        .unwrap()
                        .split('?')
                        .next()
                        .unwrap();
                    let (status, body) = if path.contains("/send/") {
                        state.accepted.store(true, Ordering::SeqCst);
                        let deadline = Instant::now() + Duration::from_secs(10);
                        while !state.release_send.load(Ordering::SeqCst) {
                            assert!(Instant::now() < deadline, "held send fixture timed out");
                            std::thread::sleep(Duration::from_millis(2));
                        }
                        (200, json!({"event_id":"$accepted"}))
                    } else if path.contains("/redact/") {
                        state.redactions.fetch_add(1, Ordering::SeqCst);
                        if state.allow_redaction.load(Ordering::SeqCst)
                            && state.leaves.load(Ordering::SeqCst) == 0
                        {
                            (200, json!({"event_id":"$redaction"}))
                        } else {
                            (403, json!({"errcode":"M_FORBIDDEN","error":"fixture refusal"}))
                        }
                    } else if path.ends_with("/leave") {
                        state.leaves.fetch_add(1, Ordering::SeqCst);
                        while state.hold_leave.load(Ordering::SeqCst) && !state.stop.load(Ordering::SeqCst) {
                            std::thread::sleep(Duration::from_millis(2));
                        }
                        (200, json!({}))
                    } else if path.ends_with("/sync") {
                        (200, json!({
                            "next_batch":"s1",
                            "rooms":{"join":{ROOM:{
                                "state":{"events":[
                                    {"type":"m.room.create","event_id":"$create","sender":"@me:localhost","state_key":"","origin_server_ts":1,"content":{"creator":"@me:localhost","room_version":"10"}},
                                    {"type":"m.room.member","event_id":"$member","sender":"@me:localhost","state_key":"@me:localhost","origin_server_ts":2,"content":{"membership":"join"}}
                                ]},
                                "timeline":{"events":[],"limited":false,"prev_batch":"p0"},
                                "summary":{"m.joined_member_count":1}
                            }}}
                        }))
                    } else if path.ends_with("/keys/upload") {
                        (200, json!({"one_time_key_counts":{"signed_curve25519":50}}))
                    } else if path.ends_with("/keys/query") {
                        (200, json!({"device_keys":{},"failures":{}}))
                    } else {
                        (404, json!({"errcode":"M_NOT_FOUND","error":"fixture not found"}))
                    };
                    let body = body.to_string();
                    let _ = write!(
                        socket,
                        "HTTP/1.1 {status} Fixture\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                        body.len()
                    );
                }));
            }
            for request in requests {
                request.join().unwrap();
            }
        });
        Self {
            origin,
            state,
            worker: Some(worker),
        }
    }

    async fn session(&self) -> ChatSession {
        self.session_with_store(None).await
    }

    async fn session_with_store(&self, store: Option<&std::path::Path>) -> ChatSession {
        let builder = Client::builder()
            .homeserver_url(&self.origin)
            .server_versions([MatrixVersion::V1_15])
            .request_config(
                RequestConfig::new()
                    .retry_limit(0)
                    .timeout(Duration::from_secs(5)),
            )
            .with_encryption_settings(matrix_sdk::encryption::EncryptionSettings {
                auto_enable_backups: false,
                auto_enable_cross_signing: false,
                ..Default::default()
            });
        let builder = match store {
            Some(path) => builder.sqlite_store(path, Some("synthetic-room-queue-test-key")),
            None => builder,
        };
        let client = builder.build().await.unwrap();
        client
            .restore_session(MatrixSession {
                meta: matrix_sdk::SessionMeta {
                    user_id: user_id!("@me:localhost").to_owned(),
                    device_id: "LEAVE-FIXTURE".into(),
                },
                tokens: SessionTokens {
                    access_token: "synthetic-leave-token".into(),
                    refresh_token: None,
                },
            })
            .await
            .unwrap();
        client.sync_once(SyncSettings::default()).await.unwrap();
        ChatSession::from_client(client).await.unwrap()
    }
}

impl Drop for Server {
    fn drop(&mut self) {
        self.state.release_send.store(true, Ordering::SeqCst);
        self.state.stop.store(true, Ordering::SeqCst);
        if let Some(worker) = self.worker.take() {
            let result = worker.join();
            if !std::thread::panicking() {
                result.unwrap();
            }
        }
    }
}

async fn wait_for(label: &str, condition: impl Fn() -> bool) {
    tokio::time::timeout(Duration::from_secs(5), async {
        while !condition() {
            tokio::time::sleep(Duration::from_millis(2)).await;
        }
    })
    .await
    .unwrap_or_else(|_| panic!("fixture did not receive {label}"));
}

#[tokio::test]
async fn cancelling_a_request_preserves_an_explicit_global_queue_pause() {
    let server = Server::new();
    let session = server.session().await;
    let queue = session.room(ROOM).unwrap().send_queue();
    session.client.send_queue().set_enabled(false).await;
    session
        .send_text(ROOM.into(), "Cancel while paused".into())
        .await
        .unwrap();
    let transaction = queue.subscribe().await.unwrap().0[0]
        .transaction_id
        .to_string();
    session
        .send_text(ROOM.into(), "Remain paused".into())
        .await
        .unwrap();

    session
        .cancel_message(ROOM.into(), transaction.clone())
        .await
        .unwrap();
    let pending = queue.subscribe().await.unwrap().0;
    assert_eq!(pending.len(), 1);
    assert_ne!(pending[0].transaction_id.as_str(), transaction);
    assert!(!session.client.send_queue().is_enabled());
    assert!(!queue.is_enabled());
    assert!(!server.state.accepted.load(Ordering::SeqCst));
    session.shutdown().await;
}

#[tokio::test]
async fn shutdown_prevents_pending_room_queue_resumption() {
    let server = Server::new();
    let session = Arc::new(server.session().await);
    let queue = session.room(ROOM).unwrap().send_queue();
    queue.set_enabled(false);
    let gate = session.queue_lifecycle.lock().await;
    let owner = session.clone();
    let closing = tokio::spawn(async move { owner.shutdown().await });
    tokio::task::yield_now().await;
    let owner = session.clone();
    let pending_queue = queue.clone();
    let resuming = tokio::spawn(async move { owner.resume_room_queue(&pending_queue).await });
    drop(gate);

    closing.await.unwrap();
    assert_eq!(
        resuming.await.unwrap().unwrap_err().kind,
        CoreErrorKind::Closed
    );
    assert!(!session.client.send_queue().is_enabled());
    assert!(!queue.is_enabled());
    assert_eq!(
        session.resume_room_queue(&queue).await.unwrap_err().kind,
        CoreErrorKind::Closed
    );
}

#[tokio::test]
async fn room_leave_waits_for_invisible_cancelled_send_cleanup() {
    let server = Server::new();
    let session = server.session().await;
    let room = session
        .client
        .get_room(room_id!("!leave:localhost"))
        .unwrap();
    let queue = room.send_queue();
    assert!(!queue.has_pending_requests().await.unwrap());

    session
        .send_text(ROOM.into(), "Cancel this send".into())
        .await
        .unwrap();
    wait_for("send", || server.state.accepted.load(Ordering::SeqCst)).await;
    let (echoes, _) = queue.subscribe().await.unwrap();
    session
        .cancel_message(ROOM.into(), echoes[0].transaction_id.to_string())
        .await
        .unwrap();
    assert!(queue.subscribe().await.unwrap().0.is_empty());
    assert!(queue.has_pending_requests().await.unwrap());
    assert_eq!(
        session.leave_room(ROOM.into()).await.unwrap_err().kind,
        CoreErrorKind::InvalidInput
    );
    assert_eq!(room.state(), RoomState::Joined);
    assert_eq!(server.state.leaves.load(Ordering::SeqCst), 0);

    server.state.release_send.store(true, Ordering::SeqCst);
    wait_for("redaction", || {
        server.state.redactions.load(Ordering::SeqCst) > 0
    })
    .await;
    // The pending check waits for the attempted redaction to settle under the
    // SDK store lock. The rejected dependent request must remain authoritative
    // even though both regular requests and visible local echoes are empty.
    assert!(queue.has_pending_requests().await.unwrap());
    assert!(
        session
            .client
            .state_store()
            .load_send_queue_requests(room.room_id())
            .await
            .unwrap()
            .is_empty()
    );
    assert!(queue.subscribe().await.unwrap().0.is_empty());
    assert_eq!(
        session.leave_room(ROOM.into()).await.unwrap_err().kind,
        CoreErrorKind::InvalidInput
    );
    assert_eq!(server.state.leaves.load(Ordering::SeqCst), 0);

    server.state.allow_redaction.store(true, Ordering::SeqCst);
    queue.set_enabled(true);
    tokio::time::timeout(Duration::from_secs(5), async {
        while queue.has_pending_requests().await.unwrap() {
            tokio::time::sleep(Duration::from_millis(2)).await;
        }
    })
    .await
    .unwrap();
    session.leave_room(ROOM.into()).await.unwrap();
    assert_eq!(room.state(), RoomState::Left);
    assert_eq!(server.state.leaves.load(Ordering::SeqCst), 1);
    session.shutdown().await;
}

#[tokio::test]
async fn failed_upload_survives_restart_and_only_the_review_exposes_later_sends() {
    let server = Server::new();
    let store = tempfile::tempdir().unwrap();
    let session = Arc::new(server.session_with_store(Some(store.path())).await);
    let room = session.room(ROOM).unwrap();
    let queue = room.send_queue();
    queue.set_enabled(false);
    let transfer = session
        .begin_attachment_upload(ROOM.into(), "note.txt".into(), "text/plain".into(), 1, None)
        .await
        .unwrap();
    transfer.write(0, vec![65]).await.unwrap();
    transfer.enqueue(None).await.unwrap();
    drop(transfer);
    assert!(session.room_send_issues().await.unwrap()[0].retrying);
    session.client.send_queue().set_enabled(false).await;
    assert!(session.room_send_issues().await.unwrap().is_empty());
    let state = session.client.state_store();
    let pending = state
        .load_send_queue_requests(room.room_id())
        .await
        .unwrap();
    // Exercise the SDK's real persisted representation of a Matrix rejection.
    use matrix_sdk::ruma::api::{
        client::uiaa::UiaaResponse,
        error::{ErrorBody, FromHttpResponseError, StandardErrorBody},
    };
    let body: StandardErrorBody =
        serde_json::from_str(r#"{"errcode":"M_TOO_LARGE","error":"SECRET"}"#).unwrap();
    let rejected = matrix_sdk::HttpError::Api(Box::new(FromHttpResponseError::Server(
        UiaaResponse::MatrixError(matrix_sdk::ruma::api::error::Error::new(
            reqwest::StatusCode::PAYLOAD_TOO_LARGE,
            ErrorBody::Standard(body),
        )),
    )));
    let error = matrix_sdk::Error::from(rejected);
    state
        .update_send_queue_request_status(
            room.room_id(),
            &pending[0].transaction_id,
            Some(matrix_sdk::QueueWedgeError::from(&error)),
        )
        .await
        .unwrap();
    for text in ["one", "two", "three"] {
        session.send_text(ROOM.into(), text.into()).await.unwrap();
    }
    let problem = session
        .failed_room_send(ROOM.into(), 0)
        .await
        .unwrap()
        .unwrap();
    assert_eq!(problem.kind, "attachment");
    assert!(problem.can_retry);
    assert_ne!(problem.transaction_id, pending[0].transaction_id.as_str());
    drop(queue);
    drop(room);
    session.shutdown().await;
    drop(session);

    let session = server.session_with_store(Some(store.path())).await;
    session.client.send_queue().set_enabled(false).await;
    let issues = session.room_send_issues().await.unwrap();
    assert_eq!(issues.len(), 1);
    let summary = &issues[0];
    assert!(!summary.retrying);
    assert_eq!(summary.transaction_id, problem.transaction_id);
    assert_eq!(summary.waiting_count, 3);
    assert!(summary.waiting.is_empty());
    assert!(summary.reason.contains("HTTP 413"));
    assert!(!summary.reason.contains("SECRET"));
    assert!(summary.review_token.is_none());
    let review = session
        .failed_room_send(ROOM.into(), 0)
        .await
        .unwrap()
        .unwrap();
    let token = review.review_token.unwrap();
    let later = &review.waiting[1];
    assert_eq!(later.preview, "two");
    assert!(
        session
            .recover_room_send(
                ROOM.into(),
                later.transaction_id.clone(),
                SendRecoveryAction::CancelWaiting,
                token.clone()
            )
            .await
            .unwrap()
    );
    assert_eq!(
        session.room_send_issues().await.unwrap()[0].waiting_count,
        2
    );
    // Neither retry nor discard can use the previous confirmation.
    for action in [SendRecoveryAction::Retry, SendRecoveryAction::Discard] {
        assert!(
            !session
                .recover_room_send(
                    ROOM.into(),
                    problem.transaction_id.clone(),
                    action,
                    token.clone()
                )
                .await
                .unwrap()
        );
    }
    let fresh = session
        .failed_room_send(ROOM.into(), 0)
        .await
        .unwrap()
        .unwrap();
    assert!(
        session
            .recover_room_send(
                ROOM.into(),
                problem.transaction_id,
                SendRecoveryAction::Discard,
                fresh.review_token.unwrap()
            )
            .await
            .unwrap()
    );
    assert!(session.room_send_issues().await.unwrap().is_empty());
    assert!(
        session
            .failed_room_send(ROOM.into(), 0)
            .await
            .unwrap()
            .is_none()
    );
    let remaining = session
        .room(ROOM)
        .unwrap()
        .send_queue()
        .subscribe()
        .await
        .unwrap()
        .0;
    assert_eq!(remaining.len(), 2);
    assert_eq!(
        remaining[0].transaction_id.as_str(),
        problem.waiting[0].transaction_id
    );
    assert_eq!(
        remaining[1].transaction_id.as_str(),
        problem.waiting[2].transaction_id
    );
    session.shutdown().await;
}

#[tokio::test]
async fn staged_file_waits_for_leave_and_rechecks_membership_before_enqueue() {
    let server = Server::new();
    let store = tempfile::tempdir().unwrap();
    let session = Arc::new(server.session_with_store(Some(store.path())).await);
    let queue = session.room(ROOM).unwrap().send_queue();
    let transfer = session
        .begin_attachment_upload(ROOM.into(), "note.txt".into(), "text/plain".into(), 1, None)
        .await
        .unwrap();
    transfer.write(0, vec![65]).await.unwrap();

    server.state.hold_leave.store(true, Ordering::SeqCst);
    let owner = session.clone();
    let leave = tokio::spawn(async move { owner.leave_room(ROOM.into()).await });
    wait_for("leave request", || {
        server.state.leaves.load(Ordering::SeqCst) == 1
    })
    .await;
    let enqueue = transfer.enqueue(None);
    tokio::pin!(enqueue);
    assert!(
        tokio::time::timeout(Duration::from_millis(100), &mut enqueue)
            .await
            .is_err()
    );
    server.state.hold_leave.store(false, Ordering::SeqCst);
    leave.await.unwrap().unwrap();
    assert_eq!(
        enqueue.await.unwrap_err().kind,
        CoreErrorKind::RoomUnavailable
    );
    assert!(!queue.has_pending_requests().await.unwrap());
    transfer.cancel().await;
    session.shutdown().await;
}

#[tokio::test]
async fn review_pages_preserve_media_order_and_check_items_outside_the_visible_page() {
    let server = Server::new();
    let store = tempfile::tempdir().unwrap();
    let session = Arc::new(server.session_with_store(Some(store.path())).await);
    session.client.send_queue().set_enabled(false).await;
    let room = session.room(ROOM).unwrap();
    let state = session.client.state_store();
    session
        .send_text(ROOM.into(), "blocked".into())
        .await
        .unwrap();
    let pending = state
        .load_send_queue_requests(room.room_id())
        .await
        .unwrap();
    state
        .update_send_queue_request_status(
            room.room_id(),
            &pending[0].transaction_id,
            Some(matrix_sdk::QueueWedgeError::CrossVerificationRequired),
        )
        .await
        .unwrap();

    let transfer = session
        .begin_attachment_upload(
            ROOM.into(),
            "first.txt".into(),
            "text/plain".into(),
            1,
            None,
        )
        .await
        .unwrap();
    transfer.write(0, vec![66]).await.unwrap();
    transfer.enqueue(None).await.unwrap();
    drop(transfer);
    let get = || session.failed_room_send(ROOM.into(), 0);
    let before = get().await.unwrap().unwrap();
    assert_eq!(before.waiting[0].kind, "attachment");
    for n in 1..=50 {
        session
            .send_text(ROOM.into(), format!("later {n}"))
            .await
            .unwrap();
    }
    let after = get().await.unwrap().unwrap();
    assert_eq!(after.waiting_count, 51);
    assert_eq!(after.waiting.len(), 50);
    assert_eq!(
        after.waiting[0].transaction_id,
        before.waiting[0].transaction_id
    );
    assert_eq!(after.waiting[49].preview, "later 49");
    let final_page = session
        .failed_room_send(ROOM.into(), 50)
        .await
        .unwrap()
        .unwrap();
    assert_eq!(final_page.waiting_offset, 50);
    assert_eq!(final_page.waiting.len(), 1);
    assert_eq!(final_page.waiting[0].preview, "later 50");
    assert_eq!(final_page.review_token, after.review_token);
    let old_token = after.review_token.unwrap();
    assert!(
        session
            .recover_room_send(
                ROOM.into(),
                final_page.waiting[0].transaction_id.clone(),
                SendRecoveryAction::CancelWaiting,
                old_token.clone()
            )
            .await
            .unwrap()
    );
    session
        .send_text(ROOM.into(), "replacement".into())
        .await
        .unwrap();
    let changed = get().await.unwrap().unwrap();
    assert_eq!(changed.waiting_count, after.waiting_count);
    assert_eq!(
        changed.waiting[49].transaction_id,
        after.waiting[49].transaction_id
    );
    assert_ne!(changed.review_token.as_ref(), Some(&old_token));
    assert!(
        !session
            .recover_room_send(
                ROOM.into(),
                after.transaction_id,
                SendRecoveryAction::Retry,
                old_token
            )
            .await
            .unwrap()
    );
    assert_eq!(
        session
            .failed_room_send(ROOM.into(), 50)
            .await
            .unwrap()
            .unwrap()
            .waiting[0]
            .preview,
        "replacement"
    );
    session.shutdown().await;
}

#[tokio::test]
async fn waiting_cancellation_rejects_a_new_blocker_after_last_read() {
    let server = Server::new();
    let session = server.session().await;
    session.client.send_queue().set_enabled(false).await;
    let room = session.room(ROOM).unwrap();
    let state = session.client.state_store();
    for body in ["first blocker", "second blocker", "later send"] {
        session.send_text(ROOM.into(), body.into()).await.unwrap();
    }
    let pending = state
        .load_send_queue_requests(room.room_id())
        .await
        .unwrap();
    state
        .update_send_queue_request_status(
            room.room_id(),
            &pending[0].transaction_id,
            Some(matrix_sdk::QueueWedgeError::CrossVerificationRequired),
        )
        .await
        .unwrap();

    let reviewed = session
        .failed_room_send(ROOM.into(), 0)
        .await
        .unwrap()
        .unwrap();
    let token = reviewed.review_token.unwrap();
    let cancel_id = reviewed.waiting[0].transaction_id.clone();
    assert_eq!(cancel_id, pending[1].transaction_id.as_str());
    // Even the current token cannot turn a waiting cancellation into a discard.
    for (id, action) in [
        (
            reviewed.transaction_id.clone(),
            SendRecoveryAction::CancelWaiting,
        ),
        (cancel_id.clone(), SendRecoveryAction::Discard),
        (cancel_id.clone(), SendRecoveryAction::Retry),
    ] {
        assert!(
            !session
                .recover_room_send(ROOM.into(), id, action, token.clone())
                .await
                .unwrap()
        );
    }
    // A second pane discards the first blocker, then the SDK wedges the next request.
    assert!(
        session
            .recover_room_send(
                ROOM.into(),
                reviewed.transaction_id,
                SendRecoveryAction::Discard,
                token.clone()
            )
            .await
            .unwrap()
    );
    state
        .update_send_queue_request_status(
            room.room_id(),
            &pending[1].transaction_id,
            Some(matrix_sdk::QueueWedgeError::CrossVerificationRequired),
        )
        .await
        .unwrap();
    let current = session
        .failed_room_send(ROOM.into(), 0)
        .await
        .unwrap()
        .unwrap();
    assert_eq!(current.transaction_id, cancel_id);

    assert!(
        !session
            .recover_room_send(
                ROOM.into(),
                cancel_id.clone(),
                SendRecoveryAction::CancelWaiting,
                token
            )
            .await
            .unwrap()
    );
    assert!(
        session
            .cancel_message(ROOM.into(), cancel_id.clone())
            .await
            .is_err()
    );
    assert!(
        session
            .retry_message(ROOM.into(), cancel_id.clone())
            .await
            .is_err()
    );
    let remaining = session
        .failed_room_send(ROOM.into(), 0)
        .await
        .unwrap()
        .unwrap();
    assert_eq!(remaining.transaction_id, cancel_id);
    assert_eq!(remaining.waiting_count, 1);
    session.shutdown().await;
}
