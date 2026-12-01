//! Lists that other users or servers can grow without limit stay well below
//! the Dart reader's 100,000-item limit, through the real SDK.
use super::*;
use matrix_sdk::{
    authentication::{SessionTokens, matrix::MatrixSession},
    config::RequestConfig,
    ruma::{api::MatrixVersion, event_id},
};
use serde_json::{Map, Value, json};
use std::{io::Write, net::TcpListener};

const USER: &str = "@fixture:localhost";
const AUTHOR: &str = "@author:localhost";
const ROOM: &str = "!receipts:localhost";
const SPACE: &str = "!space:localhost";
const EVENT: &str = "$read-event";
/// Just over the 64 readers a message carries.
const READERS: usize = 70;
/// Just over the 4,096 children a space carries.
const CHILDREN: usize = 4_100;
const JOINED: [&str; 2] = ["!joined-a:localhost", "!joined-b:localhost"];

fn state(room: &str, index: usize, kind: &str, key: &str, content: Value) -> Value {
    json!({
        "type": kind, "state_key": key, "sender": USER,
        "event_id": format!("${}-{index}", room.trim_start_matches('!').replace(':', "-")),
        "origin_server_ts": 1, "content": content
    })
}

fn joined(room: &str, mut events: Vec<Value>, extra: Value) -> Value {
    let mut create = json!({"creator": USER, "room_version": "10"});
    if room == SPACE {
        create["type"] = json!("m.space");
    }
    events.insert(0, state(room, 0, "m.room.create", "", create));
    events.insert(
        1,
        state(
            room,
            1,
            "m.room.member",
            USER,
            json!({"membership": "join"}),
        ),
    );
    let mut value = json!({
        "state": {"events": events},
        "timeline": {"events": [], "limited": false},
        "ephemeral": {"events": []},
        "account_data": {"events": []}
    });
    if let (Some(value), Some(extra)) = (value.as_object_mut(), extra.as_object()) {
        value.extend(extra.clone());
    }
    value
}

fn sync_response() -> Value {
    // Readers that are not members of the room, as a remote server can claim,
    // then the message's author after them.
    let mut readers = Map::new();
    for index in 0..READERS {
        readers.insert(
            format!("@reader-{index}:localhost"),
            json!({"ts": 10 + index}),
        );
    }
    readers.insert(AUTHOR.into(), json!({"ts": 5}));
    readers.insert(USER.into(), json!({"ts": 6}));
    let message = json!({
        "type": "m.room.message", "sender": AUTHOR, "event_id": EVENT,
        "origin_server_ts": 3, "content": {"msgtype": "m.text", "body": "fixture"}
    });
    let receipts = joined(
        ROOM,
        vec![],
        json!({
            "timeline": {"events": [message], "limited": false},
            "ephemeral": {"events": [
                {"type": "m.receipt", "content": {EVENT: {"m.read": readers}}}
            ]}
        }),
    );
    // Rooms the user has not joined come first, so a plain cut would drop
    // every room the user can open.
    let children = (0..CHILDREN - JOINED.len())
        .map(|index| format!("!child-{index}:localhost"))
        .chain(JOINED.map(str::to_owned))
        .enumerate()
        .map(|(index, child)| {
            state(
                SPACE,
                index + 2,
                "m.space.child",
                &child,
                json!({"via": ["localhost"]}),
            )
        })
        .collect();
    let mut rooms = Map::new();
    rooms.insert(ROOM.into(), receipts);
    rooms.insert(SPACE.into(), joined(SPACE, children, json!({})));
    for room in JOINED {
        rooms.insert(room.into(), joined(room, vec![], json!({})));
    }
    json!({"next_batch": "s1", "rooms": {"join": rooms}})
}

struct Server {
    origin: String,
    stop: Arc<AtomicBool>,
    worker: Option<std::thread::JoinHandle<()>>,
}

impl Server {
    fn new() -> Self {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        listener.set_nonblocking(true).unwrap();
        let origin = format!("http://{}", listener.local_addr().unwrap());
        let stop = Arc::new(AtomicBool::new(false));
        let stopping = stop.clone();
        let sync = sync_response().to_string();
        let worker = std::thread::spawn(move || {
            while !stopping.load(Ordering::SeqCst) {
                let (mut socket, _) = match listener.accept() {
                    Ok(value) => value,
                    Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => {
                        std::thread::sleep(Duration::from_millis(2));
                        continue;
                    }
                    Err(error) => panic!("list fixture accept failed: {error}"),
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
                let (status, body) = if path.ends_with("/sync") {
                    (200, sync.clone())
                } else if path.ends_with("/keys/upload") {
                    (
                        200,
                        r#"{"one_time_key_counts":{"signed_curve25519":50}}"#.into(),
                    )
                } else if path.ends_with("/keys/query") {
                    (200, r#"{"device_keys":{},"failures":{}}"#.into())
                } else {
                    (404, r#"{"errcode":"M_NOT_FOUND"}"#.into())
                };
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

    async fn session(&self) -> ChatSession {
        let client = Client::builder()
            .homeserver_url(&self.origin)
            .server_versions([MatrixVersion::V1_15])
            .request_config(
                RequestConfig::new()
                    .retry_limit(0)
                    .timeout(Duration::from_secs(10)),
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
                    access_token: "synthetic-access".into(),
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
async fn a_message_carries_a_bounded_reader_list_and_counts_every_reader() {
    let server = Server::new();
    let session = server.session().await;
    let room = session.room(ROOM).unwrap();
    let (cache, _guard) = session
        .client
        .event_cache()
        .room(room.room_id())
        .await
        .unwrap();
    tokio::time::timeout(Duration::from_secs(5), async {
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
    let timeline = session.open_timeline(&room, None, None).await.unwrap();
    let own = session.client.user_id().unwrap().to_owned();
    let (message, receipts) = tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            let items = timeline.items().await;
            let receipts = items.iter().find_map(|item| {
                let event = item.as_event()?;
                (event.event_id().map(|id| id.as_str()) == Some(EVENT))
                    .then(|| event.read_receipts().clone())
            });
            let message = map_window_for_user(items.iter().map(Arc::as_ref), Some(&own))
                .into_iter()
                .find(|message| message.event_id.as_deref() == Some(EVENT));
            if let (Some(message), Some(receipts)) = (message, receipts)
                && receipts.len() > READERS
            {
                break (message, receipts);
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .expect("the SDK timeline shows the synced receipts");
    let others = receipts.keys().filter(|reader| **reader != own).count();
    assert!(others > 64, "the fixture must exceed the cap");
    assert_eq!(message.read_by.len(), 64);
    assert_eq!(message.reader_count as usize, others);
    assert!(
        message
            .read_by
            .iter()
            .all(|reader| reader.user_id != own.as_str())
    );
    // The author's own receipt stays visible beside their message.
    if receipts.keys().any(|reader| reader.as_str() == AUTHOR) {
        assert!(
            message
                .read_by
                .iter()
                .any(|reader| reader.user_id == AUTHOR)
        );
    }
    session.shutdown().await;
}

#[tokio::test]
async fn a_space_carries_a_bounded_child_list_with_joined_rooms_first() {
    let server = Server::new();
    let session = server.session().await;
    let space = session.room(SPACE).unwrap();
    assert!(space.is_space());
    let summary = super::super::rooms::summary(&space, None).await;
    assert_eq!(summary.space_children.len(), 4_096);
    for room in JOINED {
        assert!(
            summary.space_children.iter().any(|child| child == room),
            "{room} is joined and must stay listed"
        );
    }
    session.shutdown().await;
}
