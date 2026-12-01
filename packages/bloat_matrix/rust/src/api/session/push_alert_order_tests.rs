//! Ordering push alert events against a read point through the real SDK event
//! cache, with a limited sync whose skipped messages come from /messages.
use super::*;
use matrix_sdk::{
    authentication::{SessionTokens, matrix::MatrixSession},
    config::RequestConfig,
    ruma::{api::MatrixVersion, event_id},
};
use serde_json::{Value, json};
use std::{collections::HashSet, io::Write, net::TcpListener, sync::Mutex as StdMutex};

const ROOM: &str = "!alerts:localhost";
const USER: &str = "@fixture:localhost";
const OTHER: &str = "@other:localhost";

fn message(id: &str, ts: u64) -> Value {
    json!({"type":"m.room.message","sender":OTHER,"event_id":id,"origin_server_ts":ts,
        "content":{"msgtype":"m.text","body":id}})
}

fn thread_reply(id: &str, ts: u64) -> Value {
    json!({"type":"m.room.message","sender":OTHER,"event_id":id,"origin_server_ts":ts,
        "content":{"msgtype":"m.text","body":id,
            "m.relates_to":{"rel_type":"m.thread","event_id":"$root"}}})
}

fn encrypted_thread_reply(id: &str, ts: u64) -> Value {
    json!({"type":"m.room.encrypted","sender":OTHER,"event_id":id,"origin_server_ts":ts,
        "content":{"algorithm":"m.megolm.v1.aes-sha2","ciphertext":"opaque",
            "sender_key":"key","device_id":"DEVICE","session_id":"session",
            "m.relates_to":{"rel_type":"m.thread","event_id":"$root"}}})
}

struct Server {
    origin: String,
    pages: Arc<StdMutex<Vec<String>>>,
    stop: Arc<AtomicBool>,
    worker: Option<std::thread::JoinHandle<()>>,
}

impl Server {
    /// The sync skips everything before `$m5`; /messages returns `$m4` to
    /// `$m2`, then `$m1`, then `$m0` and the start of the room.
    fn new() -> Self {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        listener.set_nonblocking(true).unwrap();
        let origin = format!("http://{}", listener.local_addr().unwrap());
        let stop = Arc::new(AtomicBool::new(false));
        let pages = Arc::new(StdMutex::new(Vec::new()));
        let stopping = stop.clone();
        let requested = pages.clone();
        let worker = std::thread::spawn(move || {
            while !stopping.load(Ordering::SeqCst) {
                let (mut socket, _) = match listener.accept() {
                    Ok(value) => value,
                    Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => {
                        std::thread::sleep(Duration::from_millis(2));
                        continue;
                    }
                    Err(error) => panic!("alert fixture accept failed: {error}"),
                };
                socket.set_nonblocking(false).unwrap();
                let request = super::tests::receive_http_request(&mut socket);
                let text = String::from_utf8_lossy(&request);
                let target = text
                    .lines()
                    .next()
                    .unwrap()
                    .split_whitespace()
                    .nth(1)
                    .unwrap();
                let (path, query) = target.split_once('?').unwrap_or((target, ""));
                let (status, body) = if path.ends_with("/sync") {
                    (200, sync_response())
                } else if path.ends_with("/messages") {
                    let from = query
                        .split('&')
                        .find_map(|pair| pair.strip_prefix("from="))
                        .unwrap_or_default()
                        .to_owned();
                    requested.lock().unwrap().push(from.clone());
                    match from.as_str() {
                        "gap" => (
                            200,
                            json!({"start":"gap","end":"older","chunk":[
                                message("$m4", 4), encrypted_thread_reply("$t3", 3), message("$m2", 2)
                            ]}),
                        ),
                        "older" => (
                            200,
                            json!({"start":"older","end":"oldest","chunk":[message("$m1", 1)]}),
                        ),
                        "oldest" => (200, json!({"start":"oldest","chunk":[message("$m0", 0)]})),
                        _ => (400, json!({"errcode":"M_INVALID_PARAM"})),
                    }
                } else if path.ends_with("/keys/upload") {
                    (200, json!({"one_time_key_counts":{"signed_curve25519":50}}))
                } else if path.ends_with("/keys/query") {
                    (200, json!({"device_keys":{},"failures":{}}))
                } else {
                    (404, json!({"errcode":"M_NOT_FOUND"}))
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
            pages,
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
            .with_threading_support(matrix_sdk::ThreadingSupport::Enabled {
                with_subscriptions: false,
            })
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
        let (cache, _guard) = session
            .client
            .event_cache()
            .room(ROOM.try_into().unwrap())
            .await
            .unwrap();
        tokio::time::timeout(Duration::from_secs(2), async {
            while cache.find_event(event_id!("$m8")).await.unwrap().is_none() {
                tokio::task::yield_now().await;
            }
        })
        .await
        .unwrap();
        session
    }

    fn pages(&self) -> Vec<String> {
        self.pages.lock().unwrap().clone()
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

fn sync_response() -> Value {
    json!({
        "next_batch":"s1", "rooms":{"join":{ROOM:{
            "state":{"events":[
                {"type":"m.room.create","state_key":"","sender":USER,"event_id":"$create","origin_server_ts":0,"content":{"creator":USER,"room_version":"10"}},
                {"type":"m.room.member","state_key":USER,"sender":USER,"event_id":"$join","origin_server_ts":0,"content":{"membership":"join"}}
            ]},
            "timeline":{"limited":true,"prev_batch":"gap","events":[
                message("$m5", 5), thread_reply("$t6", 6), message("$m7", 7), message("$m8", 8)
            ]},
            "ephemeral":{"events":[]}, "account_data":{"events":[]}
        }}}
    })
}

fn ids(values: &[&str]) -> Vec<String> {
    values.iter().map(|value| (*value).to_owned()).collect()
}

fn set(values: Vec<String>) -> HashSet<String> {
    values.into_iter().collect()
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn cached_events_at_or_before_the_read_point_are_read_outside_threads() {
    let server = Server::new();
    let session = server.session().await;
    let read = session
        .main_events_read_through(
            ROOM.into(),
            "$m7".into(),
            ids(&["$m5", "$t6", "$m7", "$m8"]),
        )
        .await
        .unwrap();
    // $m8 is newer than the read point and $t6 is a thread reply.
    assert_eq!(set(read), set(ids(&["$m5", "$m7"])));
    assert!(server.pages().is_empty(), "every event was cached");
    session.shutdown().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn skipped_events_are_found_in_at_most_two_older_pages() {
    let server = Server::new();
    let session = server.session().await;
    let read = session
        .main_events_read_through(
            ROOM.into(),
            "$m8".into(),
            // $unsynced was pushed but never synced, so it may be newer.
            ids(&[
                "$m0",
                "$m1",
                "$m2",
                "$t3",
                "$m4",
                "$m5",
                "$unsynced:localhost",
            ]),
        )
        .await
        .unwrap();
    // $t3 is an encrypted thread reply, judged by its cleartext relation;
    // $m0 is a third page away, which is not loaded.
    assert_eq!(set(read), set(ids(&["$m1", "$m2", "$m4", "$m5"])));
    assert_eq!(server.pages(), ids(&["gap", "older"]));
    session.shutdown().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn nothing_is_read_without_a_cached_read_point_or_with_invalid_input() {
    let server = Server::new();
    let session = server.session().await;
    let read = session
        .main_events_read_through(ROOM.into(), "$elsewhere".into(), ids(&["$m5", "$m7"]))
        .await
        .unwrap();
    assert!(read.is_empty());
    assert!(server.pages().is_empty());
    let none = session
        .main_events_read_through(ROOM.into(), "$m8".into(), Vec::new())
        .await
        .unwrap();
    assert!(none.is_empty());
    for (through, events) in [
        ("not-an-event", ids(&["$m5"])),
        ("$m8", ids(&["not-an-event"])),
        ("$m8", (0..101).map(|i| format!("$e{i}")).collect()),
    ] {
        let error = session
            .main_events_read_through(ROOM.into(), through.into(), events)
            .await
            .unwrap_err();
        assert_eq!(error.kind, CoreErrorKind::InvalidInput);
    }
    let error = session
        .main_events_read_through("!unknown:localhost".into(), "$m8".into(), ids(&["$m5"]))
        .await
        .unwrap_err();
    assert_eq!(error.kind, CoreErrorKind::RoomUnavailable);
    session.shutdown().await;
}
