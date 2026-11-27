//! Room pictures in summaries and thumbnails, against an owned HTTP fixture.
use super::*;
use matrix_sdk::{
    authentication::{SessionTokens, matrix::MatrixSession},
    config::RequestConfig,
    ruma::api::MatrixVersion,
};
use serde_json::{Value, json};
use std::{io::Write, net::TcpListener, sync::Mutex as StdMutex};

const USER: &str = "@fixture:localhost";
const PEER: &str = "@peer:localhost";
const OTHER: &str = "@other:localhost";
const PICTURED: &str = "!pictured:localhost";
const DIRECT: &str = "!direct:localhost";
const GROUP: &str = "!group:localhost";
const PARTIAL_GROUP: &str = "!partial-group:localhost";
const FORMER_DM: &str = "!former-dm:localhost";
const PNG: &[u8] = b"\x89PNG fixture";

fn member(user: &str, avatar: Option<&str>) -> Value {
    let mut content = json!({"membership": "join"});
    if let Some(avatar) = avatar {
        content["avatar_url"] = json!(avatar);
    }
    json!({
        "type": "m.room.member", "state_key": user, "sender": user,
        "event_id": format!("$join-{}", user.trim_start_matches('@').replace(':', "-")),
        "origin_server_ts": 2, "content": content
    })
}

fn joined_room(extra: Vec<Value>) -> Value {
    let mut state = vec![json!({
        "type": "m.room.create", "state_key": "", "sender": USER,
        "event_id": "$create", "origin_server_ts": 1,
        "content": {"creator": USER, "room_version": "10"}
    })];
    state.extend(extra);
    json!({
        "state": {"events": state},
        "timeline": {"events": [], "limited": false},
        "ephemeral": {"events": []},
        "account_data": {"events": []}
    })
}

fn sync_response() -> Value {
    let mut partial = joined_room(vec![
        member(USER, None),
        member(PEER, Some("mxc://localhost/peer")),
    ]);
    partial["summary"] = json!({"m.joined_member_count": 3});
    let mut former_peer = member(PEER, Some("mxc://localhost/peer"));
    former_peer["content"]["membership"] = json!("leave");
    json!({
        "next_batch": "s1",
        "account_data": {"events": [
            {"type": "m.direct", "content": {PEER: [DIRECT, GROUP, PARTIAL_GROUP, FORMER_DM]}}
        ]},
        "rooms": {"join": {
            PICTURED: joined_room(vec![
                member(USER, None),
                json!({
                    "type": "m.room.avatar", "state_key": "", "sender": USER,
                    "event_id": "$avatar", "origin_server_ts": 3,
                    "content": {"url": "mxc://localhost/room"}
                }),
            ]),
            DIRECT: joined_room(vec![
                member(USER, Some("mxc://localhost/me")),
                member(PEER, Some("mxc://localhost/peer")),
            ]),
            PARTIAL_GROUP: partial,
            FORMER_DM: joined_room(vec![member(USER, None), former_peer, member(OTHER, None)]),
            GROUP: joined_room(vec![
                member(USER, None),
                member(PEER, Some("mxc://localhost/peer")),
                member(OTHER, Some("mxc://localhost/other")),
            ]),
        }}
    })
}

struct Server {
    origin: String,
    thumbnails: Arc<StdMutex<Vec<String>>>,
    stop: Arc<AtomicBool>,
    worker: Option<std::thread::JoinHandle<()>>,
}

impl Server {
    fn new() -> Self {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        listener.set_nonblocking(true).unwrap();
        let origin = format!("http://{}", listener.local_addr().unwrap());
        let stop = Arc::new(AtomicBool::new(false));
        let thumbnails = Arc::new(StdMutex::new(Vec::new()));
        let (stopping, requested) = (stop.clone(), thumbnails.clone());
        let worker = std::thread::spawn(move || {
            while !stopping.load(Ordering::SeqCst) {
                let (mut socket, _) = match listener.accept() {
                    Ok(value) => value,
                    Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => {
                        std::thread::sleep(Duration::from_millis(2));
                        continue;
                    }
                    Err(error) => panic!("avatar fixture accept failed: {error}"),
                };
                socket.set_nonblocking(false).unwrap();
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
                    .unwrap()
                    .to_owned();
                let (status, kind, body): (u16, &str, Vec<u8>) = if path.ends_with("/sync") {
                    (
                        200,
                        "application/json",
                        sync_response().to_string().into_bytes(),
                    )
                } else if let Some((_, media)) = path.split_once("/media/thumbnail/") {
                    requested.lock().unwrap().push(media.to_owned());
                    (200, "image/png", PNG.to_vec())
                } else if path.ends_with("/keys/upload") {
                    (
                        200,
                        "application/json",
                        br#"{"one_time_key_counts":{"signed_curve25519":50}}"#.to_vec(),
                    )
                } else if path.ends_with("/keys/query") {
                    (
                        200,
                        "application/json",
                        br#"{"device_keys":{},"failures":{}}"#.to_vec(),
                    )
                } else {
                    (
                        404,
                        "application/json",
                        br#"{"errcode":"M_NOT_FOUND"}"#.to_vec(),
                    )
                };
                let _ = write!(
                    socket,
                    "HTTP/1.1 {status} Fixture\r\nContent-Type: {kind}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                    body.len()
                );
                let _ = socket.write_all(&body);
            }
        });
        Self {
            origin,
            thumbnails,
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
        let session = ChatSession::from_client(client).await.unwrap();
        session
            .client
            .sync_once(SyncSettings::default().timeout(Duration::from_millis(1)))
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

#[tokio::test]
async fn rooms_show_their_picture_and_direct_chats_fall_back_to_the_peer() {
    let server = Server::new();
    let session = server.session().await;
    let avatars: HashMap<_, _> = session
        .room_summaries()
        .await
        .into_iter()
        .map(|room| (room.id, room.avatar))
        .collect();
    assert_eq!(avatars[PICTURED].as_deref(), Some("mxc://localhost/room"));
    // A one-to-one chat uses the other person's picture, never the user's own.
    assert_eq!(avatars[DIRECT].as_deref(), Some("mxc://localhost/peer"));
    // A group without a picture does not borrow a member's.
    assert_eq!(avatars[GROUP], None);
    assert_eq!(avatars[PARTIAL_GROUP], None);
    assert_eq!(avatars[FORMER_DM], None);
    session.shutdown().await;
}

#[tokio::test]
async fn room_thumbnails_require_the_current_picture() {
    let server = Server::new();
    let session = server.session().await;
    let image = session
        .room_thumbnail(DIRECT.into(), "mxc://localhost/peer".into())
        .await
        .unwrap();
    assert_eq!(image.as_deref(), Some(PNG));
    for (room, stale) in [
        (DIRECT, "mxc://localhost/me"),
        (PICTURED, "mxc://localhost/old"),
        (GROUP, "mxc://localhost/peer"),
        (PARTIAL_GROUP, "mxc://localhost/peer"),
        (FORMER_DM, "mxc://localhost/peer"),
    ] {
        assert_eq!(
            session
                .room_thumbnail(room.into(), stale.into())
                .await
                .unwrap(),
            None
        );
    }
    assert_eq!(
        *server.thumbnails.lock().unwrap(),
        ["localhost/peer".to_owned()]
    );
    session.shutdown().await;
}
