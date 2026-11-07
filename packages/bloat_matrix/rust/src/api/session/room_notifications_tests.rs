//! Real SDK rule commands and cached projections against an owned HTTP fixture.
use super::*;
use matrix_sdk::{
    authentication::{SessionTokens, matrix::MatrixSession},
    config::RequestConfig,
    ruma::{api::MatrixVersion, push::Ruleset},
};
use serde_json::{Value, json};
use std::{io::Write, net::TcpListener, sync::Mutex as StdMutex};

const ROOM: &str = "!notifications:localhost";
const USER: &str = "@fixture:localhost";

struct State {
    rules: Option<Value>,
    writes: Vec<(String, String)>,
    reject_writes: bool,
    syncs: u32,
}

struct Server {
    origin: String,
    state: Arc<StdMutex<State>>,
    stop: Arc<AtomicBool>,
    worker: Option<std::thread::JoinHandle<()>>,
}

impl Server {
    fn new(rules: Option<Value>) -> Self {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        listener.set_nonblocking(true).unwrap();
        let origin = format!("http://{}", listener.local_addr().unwrap());
        let stop = Arc::new(AtomicBool::new(false));
        let state = Arc::new(StdMutex::new(State {
            rules,
            writes: Vec::new(),
            reject_writes: false,
            syncs: 0,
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
                    Err(error) => panic!("notification fixture accept failed: {error}"),
                };
                socket.set_nonblocking(false).unwrap();
                let request = super::tests::receive_http_request(&mut socket);
                let text = String::from_utf8_lossy(&request);
                let mut route = text.lines().next().unwrap().split_whitespace();
                let method = route.next().unwrap();
                let path = route.next().unwrap().split('?').next().unwrap();
                let mut state = shared.lock().unwrap();
                let (status, body) = if path.ends_with("/sync") {
                    state.syncs += 1;
                    let account_data = state
                        .rules
                        .as_ref()
                        .map(|rules| {
                            json!({
                                "type":"m.push_rules", "content":{"global":rules}
                            })
                        })
                        .into_iter()
                        .collect::<Vec<_>>();
                    (
                        200,
                        json!({
                            "next_batch":format!("s{}", state.syncs),
                            "account_data":{"events":account_data},
                            "rooms":{"join":{ROOM:{
                                "state":{"events":[
                                    {"type":"m.room.create","state_key":"","sender":USER,"event_id":"$create","origin_server_ts":1,"content":{"creator":USER,"room_version":"10"}},
                                    {"type":"m.room.member","state_key":USER,"sender":USER,"event_id":"$join","origin_server_ts":2,"content":{"membership":"join"}},
                                    {"type":"m.room.encryption","state_key":"","sender":USER,"event_id":"$encryption","origin_server_ts":3,"content":{"algorithm":"m.megolm.v1.aes-sha2"}}
                                ]},
                                "summary":{"m.joined_member_count":3},
                                "timeline":{"events":[],"limited":false},
                                "ephemeral":{"events":[]},"account_data":{"events":[]}
                            }}}
                        }),
                    )
                } else if path.contains("/pushrules/") {
                    state.writes.push((method.to_owned(), path.to_owned()));
                    if state.reject_writes {
                        (
                            403,
                            json!({"errcode":"M_FORBIDDEN","error":"private-fixture-detail"}),
                        )
                    } else {
                        (200, json!({}))
                    }
                } else if path.contains("/join/") || path.ends_with("/join") {
                    (200, json!({"room_id":"!unknown:localhost"}))
                } else {
                    (404, json!({"errcode":"M_NOT_FOUND"}))
                };
                drop(state);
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
            stop,
            worker: Some(worker),
        }
    }

    async fn session(&self) -> ChatSession {
        let client = Client::builder()
            .homeserver_url(&self.origin)
            .server_versions([MatrixVersion::V1_15])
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
        client
            .restore_session(MatrixSession {
                meta: matrix_sdk::SessionMeta {
                    user_id: USER.try_into().unwrap(),
                    device_id: "FIXTURE".into(),
                },
                tokens: SessionTokens {
                    access_token: "synthetic-token".into(),
                    refresh_token: None,
                },
            })
            .await
            .unwrap();
        ChatSession::from_client(client).await.unwrap()
    }

    async fn sync(&self, session: &ChatSession) -> RoomSummary {
        session
            .client
            .sync_once(SyncSettings::default().timeout(Duration::from_millis(1)))
            .await
            .unwrap();
        session
            .room_summaries()
            .await
            .into_iter()
            .find(|room| room.id == ROOM)
            .unwrap()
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

fn rules(muted: bool) -> Value {
    let user = matrix_sdk::ruma::UserId::parse(USER).unwrap();
    let mut rules = serde_json::to_value(Ruleset::server_default(&user)).unwrap();
    // The encrypted group default is mentions-only. Unmute must restore this
    // rather than inserting an all-messages room override.
    for rule in rules["underride"].as_array_mut().unwrap() {
        if rule["rule_id"] == ".m.rule.encrypted" {
            rule["enabled"] = json!(false);
        }
    }
    if muted {
        rules["override"].as_array_mut().unwrap().insert(
            0,
            json!({
                "rule_id":ROOM, "default":false, "enabled":true, "actions":[],
                "conditions":[{"kind":"event_match","key":"room_id","pattern":ROOM}]
            }),
        );
    }
    rules
}

#[tokio::test]
async fn room_mute_acknowledges_sdk_cache_and_unmute_restores_default_without_sync() {
    let server = Server::new(Some(rules(false)));
    let session = server.session().await;
    let before = server.sync(&session).await;
    assert_eq!(
        before.notification_mode,
        Some(RoomNotificationMode::MentionsAndKeywords)
    );
    let muted = session.set_room_muted(ROOM.into(), true).await.unwrap();
    assert_eq!(
        muted.room.unwrap().notification_mode,
        Some(RoomNotificationMode::Muted)
    );
    assert!(muted.revision > 0);
    tokio::time::timeout(Duration::from_secs(1), session.room_changes.notified())
        .await
        .unwrap();
    let unmuted = session.set_room_muted(ROOM.into(), false).await.unwrap();
    assert_eq!(
        unmuted.room.unwrap().notification_mode,
        before.notification_mode
    );
    assert!(unmuted.revision > muted.revision);
    let writes = server.state.lock().unwrap().writes.clone();
    assert_eq!(writes.len(), 2);
    assert_eq!(writes[0].0, "PUT");
    assert!(writes[0].1.contains("/override/"));
    assert_eq!(writes[1].0, "DELETE");
    // A stale Unmute action must not create an AllMessages rule.
    session.set_room_muted(ROOM.into(), false).await.unwrap();
    assert_eq!(server.state.lock().unwrap().writes, writes);
    session.shutdown().await;
}

#[tokio::test]
async fn room_notification_settings_follow_remote_sync_and_preserve_failed_writes() {
    let server = Server::new(Some(rules(false)));
    let session = server.session().await;
    server.sync(&session).await;
    let view = session.timeline_view().unwrap();
    view.shutdown().await;
    drop(view);
    server.state.lock().unwrap().rules = Some(rules(true));
    assert_eq!(
        server.sync(&session).await.notification_mode,
        Some(RoomNotificationMode::Muted)
    );
    server.state.lock().unwrap().rules = Some(rules(false));
    assert_eq!(
        server.sync(&session).await.notification_mode,
        Some(RoomNotificationMode::MentionsAndKeywords)
    );
    server.state.lock().unwrap().reject_writes = true;
    let revision = session.action_revision.load(Ordering::SeqCst);
    let failure = session.set_room_muted(ROOM.into(), true).await.unwrap_err();
    assert_eq!(failure.kind, CoreErrorKind::Network);
    assert!(failure.retryable);
    assert!(!failure.message.contains("private-fixture-detail"));
    assert_eq!(session.action_revision.load(Ordering::SeqCst), revision);
    assert_eq!(
        session.room_summaries().await[0].notification_mode,
        Some(RoomNotificationMode::MentionsAndKeywords)
    );
    session.shutdown().await;
}

#[tokio::test]
async fn unknown_notification_rules_or_encryption_are_not_projected_as_unmuted() {
    let server = Server::new(None);
    let session = server.session().await;
    assert_eq!(server.sync(&session).await.notification_mode, None);
    assert!(
        session
            .set_room_muted(ROOM.into(), true)
            .await
            .unwrap_err()
            .retryable
    );
    assert!(server.state.lock().unwrap().writes.is_empty());
    server.state.lock().unwrap().rules = Some(rules(false));
    assert_eq!(
        server.sync(&session).await.notification_mode,
        Some(RoomNotificationMode::MentionsAndKeywords)
    );
    let unknown = RoomId::parse("!unknown:localhost").unwrap();
    let room = session.client.join_room_by_id(&unknown).await.unwrap();
    assert!(room.encryption_state().is_unknown());
    let settings = session.room_notifications.current().await.unwrap();
    assert_eq!(
        super::super::room_notifications::mode(&room, Some(&settings)).await,
        None
    );
    assert!(
        session
            .set_room_muted(unknown.to_string(), false)
            .await
            .unwrap_err()
            .retryable
    );
    assert!(server.state.lock().unwrap().writes.is_empty());
    assert_eq!(
        session
            .set_room_muted(unknown.to_string(), true)
            .await
            .unwrap()
            .room
            .unwrap()
            .notification_mode,
        Some(RoomNotificationMode::Muted)
    );
    assert!(
        session
            .set_room_muted(unknown.to_string(), false)
            .await
            .unwrap_err()
            .retryable
    );
    session.shutdown().await;
}
