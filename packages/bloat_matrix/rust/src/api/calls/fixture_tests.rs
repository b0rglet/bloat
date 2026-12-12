//! Call signalling between two Bloat devices on the disposable MatrixRTC
//! stack. Run with `dart tool/run_native_call_tests.dart`.

use std::time::Duration;

use base64::{Engine as _, engine::general_purpose::URL_SAFE_NO_PAD};
use matrix_sdk::{
    Client,
    config::SyncSettings,
    ruma::{
        OwnedRoomId,
        api::client::{room::create_room, uiaa},
        events::{InitialStateEvent, StateEventType, room::encryption::RoomEncryptionEventContent},
    },
};
use serde_json::Value;
use tokio::sync::mpsc::UnboundedReceiver;
use tokio_util::sync::CancellationToken;

use super::{CallIntent, CallUpdate, MediaKey, RtcCall, membership};
use crate::api::ChatSession;

struct Fixture {
    server: String,
    livekit: String,
    password: String,
}

/// The fixture's settings; the password is read from standard input once per
/// test process.
fn fixture() -> &'static Fixture {
    static FIXTURE: std::sync::OnceLock<Fixture> = std::sync::OnceLock::new();
    FIXTURE.get_or_init(read_fixture)
}

fn read_fixture() -> Fixture {
    let server = std::env::var("BLOAT_TEST_SERVER").expect("local test server URL");
    let livekit = std::env::var("BLOAT_TEST_LIVEKIT_URL").expect("local LiveKit URL");
    let mut line = String::new();
    std::io::stdin()
        .read_line(&mut line)
        .expect("private fixture pipe");
    let credentials: Value = serde_json::from_str(&line).expect("fixture credentials");
    Fixture {
        server,
        livekit,
        password: credentials["password"]
            .as_str()
            .expect("password")
            .to_owned(),
    }
}

async fn sign_in(fixture: &Fixture, name: &str, dir: &tempfile::TempDir) -> ChatSession {
    let session = ChatSession::login(
        fixture.server.clone(),
        name.to_owned(),
        fixture.password.clone(),
        dir.path().to_str().unwrap().to_owned(),
        "bloat-local-test-key-not-a-real-account-secret".to_owned(),
    )
    .await
    .unwrap();
    session.client.sync_once(settings()).await.unwrap();
    // Bloat shares keys with cross-signed devices only.
    if let Err(error) = session
        .client
        .encryption()
        .bootstrap_cross_signing(None)
        .await
    {
        let response = error.as_uiaa_response().expect("password UIAA challenge");
        let mut auth = uiaa::Password::new(
            uiaa::UserIdentifier::Matrix(uiaa::MatrixUserIdentifier::new(
                session.client.user_id().unwrap().to_string(),
            )),
            fixture.password.clone(),
        );
        auth.session = response.session.clone();
        session
            .client
            .encryption()
            .bootstrap_cross_signing(Some(uiaa::AuthData::Password(auth)))
            .await
            .unwrap();
    }
    session
}

fn settings() -> SyncSettings {
    SyncSettings::default().timeout(Duration::from_millis(50))
}

/// Keeps `client` syncing until the token is cancelled, as the app does.
fn keep_syncing(client: Client, stop: CancellationToken) {
    tokio::spawn(async move {
        while !stop.is_cancelled() {
            if client.sync_once(settings()).await.is_err() {
                tokio::time::sleep(Duration::from_millis(100)).await;
            }
        }
    });
}

/// Reads updates until `done` finds what it waits for.
async fn until<T>(
    updates: &mut UnboundedReceiver<CallUpdate>,
    seen: &mut Vec<CallUpdate>,
    what: &str,
    mut done: impl FnMut(&[CallUpdate]) -> Option<T>,
) -> T {
    tokio::time::timeout(Duration::from_secs(90), async {
        loop {
            if let Some(found) = done(seen) {
                return found;
            }
            seen.push(updates.recv().await.expect("call updates"));
        }
    })
    .await
    .unwrap_or_else(|_| panic!("timed out waiting for {what}; saw {seen:#?}"))
}

fn own_keys(seen: &[CallUpdate]) -> Vec<MediaKey> {
    seen.iter()
        .filter_map(|update| match update {
            CallUpdate::OwnKey(key) => Some(key.clone()),
            _ => None,
        })
        .collect()
}

fn remote_key<'a>(seen: &'a [CallUpdate], identity: &str) -> Option<&'a MediaKey> {
    seen.iter().rev().find_map(|update| match update {
        CallUpdate::RemoteKey {
            identity: from,
            key,
        } if from == identity => Some(key),
        _ => None,
    })
}

fn claims(jwt: &str) -> Value {
    let payload = jwt.split('.').nth(1).expect("JWT payload");
    serde_json::from_slice(&URL_SAFE_NO_PAD.decode(payload).unwrap()).unwrap()
}

async fn encrypted_room(alice: &Client, bob: &Client) -> OwnedRoomId {
    let mut request = create_room::v3::Request::new();
    request.invite = vec![bob.user_id().unwrap().to_owned()];
    request.initial_state = vec![
        InitialStateEvent::with_empty_state_key(
            RoomEncryptionEventContent::with_recommended_defaults(),
        )
        .to_raw_any(),
    ];
    // As Element creates rooms: everyone may join calls.
    request.power_level_content_override = Some(
        matrix_sdk::ruma::serde::Raw::new(&serde_json::json!({
            "events": { membership::MEMBER_EVENT_TYPE: 0 },
        }))
        .unwrap()
        .cast_unchecked(),
    );
    let room_id = alice
        .create_room(request)
        .await
        .unwrap()
        .room_id()
        .to_owned();
    bob.join_room_by_id(&room_id).await.unwrap();
    room_id
}

/// Two signed-in, cross-signed devices in an encrypted room that lets
/// everyone join calls, both syncing until `stop` is cancelled.
struct Pair {
    _sessions: (ChatSession, ChatSession),
    _dirs: (tempfile::TempDir, tempfile::TempDir),
    clients: (Client, Client),
    rooms: (matrix_sdk::Room, matrix_sdk::Room),
    stop: CancellationToken,
}

async fn pair(first: &str, second: &str) -> Pair {
    let fixture = fixture();
    let (alice_dir, bob_dir) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let alice = sign_in(fixture, first, &alice_dir).await;
    let bob = sign_in(fixture, second, &bob_dir).await;
    let (alice_client, bob_client) = ((*alice.client).clone(), (*bob.client).clone());
    let room_id = encrypted_room(&alice_client, &bob_client).await;
    let stop = CancellationToken::new();
    keep_syncing(alice_client.clone(), stop.clone());
    keep_syncing(bob_client.clone(), stop.clone());
    // Each must know the other's cross-signed device before sharing keys.
    for (client, other) in [(&alice_client, &bob_client), (&bob_client, &alice_client)] {
        client
            .encryption()
            .request_user_identity(other.user_id().unwrap())
            .await
            .unwrap();
    }
    let wait_for_room = |client: Client| {
        let room_id = room_id.clone();
        async move {
            for _ in 0..200 {
                if let Some(room) = client.get_room(&room_id)
                    && room.state() == matrix_sdk::RoomState::Joined
                {
                    return room;
                }
                tokio::time::sleep(Duration::from_millis(50)).await;
            }
            panic!("room never joined");
        }
    };
    let alice_room = wait_for_room(alice_client.clone()).await;
    let bob_room = wait_for_room(bob_client.clone()).await;
    Pair {
        _sessions: (alice, bob),
        _dirs: (alice_dir, bob_dir),
        clients: (alice_client, bob_client),
        rooms: (alice_room, bob_room),
        stop,
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "requires the disposable MatrixRTC stack: dart tool/run_native_call_tests.dart"]
async fn calls_fixture_two_bloat_devices_share_membership_and_keys() {
    let fixture = fixture();
    let pair = pair("call_alice", "call_bob").await;
    let (alice_client, bob_client) = pair.clients.clone();
    let (alice_room, bob_room) = pair.rooms.clone();
    let stop = pair.stop.clone();

    assert!(
        !membership::supports_delayed_events(&alice_client).await,
        "the fixture's Tuwunel has no MSC4140; the leave must not be scheduled"
    );

    let (alice_call, mut alice_updates) =
        RtcCall::join(alice_client.clone(), alice_room.clone(), CallIntent::Audio)
            .await
            .unwrap();
    let (bob_call, mut bob_updates) =
        RtcCall::join(bob_client.clone(), bob_room.clone(), CallIntent::Video)
            .await
            .unwrap();
    let alice_identity = alice_call.identity();
    let bob_identity = bob_call.identity();
    assert_eq!(
        alice_identity,
        format!(
            "{}:{}",
            alice_client.user_id().unwrap(),
            alice_client.device_id().unwrap()
        )
    );

    // Both get grants for the same LiveKit room, as themselves.
    let (alice_url, alice_jwt) = alice_call.sfu();
    let (bob_url, bob_jwt) = bob_call.sfu();
    assert_eq!(alice_url, fixture.livekit);
    assert_eq!(bob_url, fixture.livekit);
    let (alice_claims, bob_claims) = (claims(alice_jwt), claims(bob_jwt));
    assert_eq!(alice_claims["sub"], alice_identity.as_str());
    assert_eq!(bob_claims["sub"], bob_identity.as_str());
    assert_eq!(alice_claims["video"]["room"], bob_claims["video"]["room"]);

    // Each sees the other as a Bloat participant and gets the other's key.
    let (mut alice_seen, mut bob_seen) = (Vec::new(), Vec::new());
    let sees = |identity: String| {
        move |seen: &[CallUpdate]| {
            seen.iter().rev().find_map(|update| match update {
                CallUpdate::Participants(list) => list
                    .iter()
                    .find(|p| p.identity == identity)
                    .map(|p| (p.bloat, p.intent.clone())),
                _ => None,
            })
        }
    };
    assert_eq!(
        until(
            &mut alice_updates,
            &mut alice_seen,
            "Bob's membership",
            sees(bob_identity.clone())
        )
        .await,
        (true, Some("video".to_owned()))
    );
    assert_eq!(
        until(
            &mut bob_updates,
            &mut bob_seen,
            "Alice's membership",
            sees(alice_identity.clone())
        )
        .await,
        (true, Some("audio".to_owned()))
    );
    let from_bob = until(&mut alice_updates, &mut alice_seen, "Bob's key", |seen| {
        remote_key(seen, &bob_identity).cloned()
    })
    .await;
    let from_alice = until(&mut bob_updates, &mut bob_seen, "Alice's key", |seen| {
        remote_key(seen, &alice_identity).cloned()
    })
    .await;
    assert!(
        own_keys(&bob_seen).contains(&from_bob),
        "Alice got Bob's own key"
    );
    assert!(
        own_keys(&alice_seen).contains(&from_alice),
        "Bob got Alice's own key"
    );

    // When Bob leaves, Alice sees the call empty and replaces her key.
    let before = own_keys(&alice_seen).last().unwrap().index;
    bob_call.leave().await;
    until(&mut alice_updates, &mut alice_seen, "Bob leaving", |seen| {
        matches!(seen.last(), Some(CallUpdate::Participants(list)) if list.is_empty()).then_some(())
    })
    .await;
    let rotated = until(&mut alice_updates, &mut alice_seen, "a new key", |seen| {
        own_keys(seen)
            .into_iter()
            .find(|key| key.index == keys_next(before))
    })
    .await;
    assert_ne!(rotated.key, own_keys(&alice_seen)[0].key);

    // Bob's membership state is empty after leaving.
    let key = membership::state_key(
        bob_client.user_id().unwrap().as_str(),
        bob_client.device_id().unwrap().as_str(),
        bob_room.clone_info().room_version(),
    );
    let mut content = Value::Null;
    for _ in 0..100 {
        if let Some(matrix_sdk::deserialized_responses::RawAnySyncOrStrippedState::Sync(raw)) =
            bob_room
                .get_state_event(StateEventType::from(membership::MEMBER_EVENT_TYPE), &key)
                .await
                .unwrap()
        {
            content = raw.deserialize_as::<Value>().unwrap()["content"].clone();
            if content == serde_json::json!({}) {
                break;
            }
        }
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    assert_eq!(content, serde_json::json!({}));

    alice_call.leave().await;
    stop.cancel();
}

fn keys_next(index: u8) -> u8 {
    super::keys::next_index(Some(index))
}

/// Root mean square of one frame's samples.
#[cfg(any(target_os = "macos", target_os = "ios"))]
fn rms(samples: &[i16]) -> f64 {
    if samples.is_empty() {
        return 0.0;
    }
    let sum: f64 = samples.iter().map(|&s| f64::from(s) * f64::from(s)).sum();
    (sum / samples.len() as f64).sqrt()
}

#[cfg(any(target_os = "macos", target_os = "ios"))]
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "requires the disposable MatrixRTC stack: dart tool/run_native_call_tests.dart"]
async fn calls_fixture_encrypted_audio_reaches_the_other_bloat_device() {
    use futures_util::StreamExt as _;
    use livekit::{RoomEvent, track::RemoteTrack, webrtc::audio_stream::native::NativeAudioStream};

    use super::media::{self, CallMedia};

    let pair = pair("call_carol", "call_dave").await;
    let (carol_client, dave_client) = pair.clients.clone();
    let (carol_room, dave_room) = pair.rooms.clone();
    let (carol_call, mut carol_updates) =
        RtcCall::join(carol_client, carol_room, CallIntent::Audio)
            .await
            .unwrap();
    let (dave_call, mut dave_updates) = RtcCall::join(dave_client, dave_room, CallIntent::Audio)
        .await
        .unwrap();
    let carol_identity = carol_call.identity();

    let (url, jwt) = carol_call.sfu();
    let (mut carol_media, _carol_events) =
        CallMedia::connect(url, jwt, &carol_identity).await.unwrap();
    let (url, jwt) = dave_call.sfu();
    let (mut dave_media, mut dave_events) = CallMedia::connect(url, jwt, &dave_call.identity())
        .await
        .unwrap();

    // Carol speaks: a 440 Hz tone, encrypted with her MatrixRTC key.
    let source = media::audio_source();
    carol_media.publish_audio(&source).await.unwrap();
    let speaking = pair.stop.child_token();
    tokio::spawn({
        let source = source.clone();
        let speaking = speaking.clone();
        async move {
            let mut tick = tokio::time::interval(Duration::from_millis(10));
            let mut frame = 0;
            while !speaking.is_cancelled() {
                tick.tick().await;
                let _ = source.capture_frame(&media::tone(440.0, frame)).await;
                frame += 1;
            }
        }
    });

    // Dave subscribes to Carol's track but holds back her key: her frames
    // arrive and stay undecryptable, so he hears silence.
    let mut held: Vec<CallUpdate> = Vec::new();
    let mut frames = tokio::time::timeout(Duration::from_secs(60), async {
        loop {
            while let Ok(update) = carol_updates.try_recv() {
                carol_media.apply(&update);
            }
            while let Ok(update) = dave_updates.try_recv() {
                match update {
                    CallUpdate::RemoteKey { .. } => held.push(update),
                    other => dave_media.apply(&other),
                }
            }
            if let Ok(Some(RoomEvent::TrackSubscribed {
                track: RemoteTrack::Audio(track),
                participant,
                ..
            })) = tokio::time::timeout(Duration::from_millis(50), dave_events.recv()).await
                && participant.identity().as_str() == carol_identity
            {
                return NativeAudioStream::new(track.rtc_track(), media::SAMPLE_RATE as i32, 1);
            }
        }
    })
    .await
    .expect("Dave never subscribed to Carol's track");
    let mut silent = 0;
    let mut loud = 0;
    let deadline = tokio::time::Instant::now() + Duration::from_secs(3);
    while tokio::time::Instant::now() < deadline {
        while let Ok(update) = dave_updates.try_recv() {
            held.push(update);
        }
        if let Ok(Some(frame)) =
            tokio::time::timeout(Duration::from_millis(50), frames.next()).await
        {
            if rms(&frame.data) > 1_000.0 {
                loud += 1
            } else {
                silent += 1
            }
        }
    }
    assert!(
        held.iter().any(|update| matches!(update, CallUpdate::RemoteKey { identity, .. } if *identity == carol_identity)),
        "Carol's key reached Dave"
    );
    assert!(
        silent > 50 && loud == 0,
        "without the key Dave heard {loud} loud and {silent} silent frames"
    );

    // With Carol's MatrixRTC key, Dave hears her tone.
    for update in held.drain(..) {
        dave_media.apply(&update);
    }
    let heard = tokio::time::timeout(Duration::from_secs(30), async {
        let mut loud_frames = 0;
        loop {
            while let Ok(update) = dave_updates.try_recv() {
                dave_media.apply(&update);
            }
            if let Ok(Some(frame)) =
                tokio::time::timeout(Duration::from_millis(50), frames.next()).await
                && rms(&frame.data) > 1_000.0
            {
                loud_frames += 1;
                if loud_frames >= 50 {
                    return loud_frames;
                }
            }
        }
    })
    .await;
    speaking.cancel();
    assert!(
        heard.is_ok(),
        "Dave never heard Carol's tone after applying her key"
    );

    carol_media.close().await;
    dave_media.close().await;
    carol_call.leave().await;
    dave_call.leave().await;
    pair.stop.cancel();
}

/// matrix-js-sdk (what Element Call runs on) as an independent participant,
/// driven through tool/matrix_js_client.mjs's JSON-line protocol.
struct JsClient {
    child: std::process::Child,
    input: std::process::ChildStdin,
    output: std::io::Lines<std::io::BufReader<std::process::ChildStdout>>,
    next: u64,
}

impl JsClient {
    fn start() -> Self {
        let node = std::env::var("BLOAT_TEST_JS_NODE").expect("Node for the JS client");
        let script = std::env::var("BLOAT_TEST_JS_CLIENT").expect("JS client script");
        let mut child = std::process::Command::new(node)
            .arg(script)
            .stdin(std::process::Stdio::piped())
            .stdout(std::process::Stdio::piped())
            .spawn()
            .expect("JS client");
        let input = child.stdin.take().unwrap();
        let output = std::io::BufRead::lines(std::io::BufReader::new(child.stdout.take().unwrap()));
        Self {
            child,
            input,
            output,
            next: 0,
        }
    }

    /// Runs one operation; the JS client answers each in order.
    fn call(&mut self, mut operation: Value) -> Value {
        use std::io::Write as _;
        self.next += 1;
        operation["id"] = serde_json::json!(self.next);
        let op = operation["op"].clone();
        tokio::task::block_in_place(|| {
            writeln!(self.input, "{operation}").unwrap();
            loop {
                let line = self.output.next().expect("JS client output").unwrap();
                let Ok(reply) = serde_json::from_str::<Value>(&line) else {
                    continue;
                };
                if reply["id"] == serde_json::json!(self.next) {
                    assert!(reply.get("error").is_none(), "JS {op} failed: {reply}");
                    return reply["result"].clone();
                }
            }
        })
    }
}

impl Drop for JsClient {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "requires the disposable MatrixRTC stack: dart tool/run_native_call_tests.dart"]
async fn calls_fixture_matrix_js_sdk_and_bloat_exchange_membership_and_keys() {
    use base64::engine::general_purpose::STANDARD;

    let fixture = fixture();
    let dir = tempfile::tempdir().unwrap();
    let bloat = sign_in(fixture, "call_erin", &dir).await;
    let client = (*bloat.client).clone();
    let mut js = JsClient::start();
    let login = js.call(serde_json::json!({
        "op": "login", "server": fixture.server, "user": "call_frank", "password": fixture.password,
    }));
    js.call(serde_json::json!({
        "op": "bootstrap", "password": fixture.password, "passphrase": "bloat-local-test-passphrase",
    }));
    let js_user = matrix_sdk::ruma::OwnedUserId::try_from(login["user"].as_str().unwrap()).unwrap();
    let js_identity = format!("{}:{}", js_user, login["device"].as_str().unwrap());

    // Bloat's room, as Bloat creates group rooms: everyone may join calls.
    let mut request = create_room::v3::Request::new();
    request.invite = vec![js_user.clone()];
    request.initial_state = vec![
        InitialStateEvent::with_empty_state_key(
            RoomEncryptionEventContent::with_recommended_defaults(),
        )
        .to_raw_any(),
    ];
    request.power_level_content_override = Some(
        matrix_sdk::ruma::serde::Raw::new(&serde_json::json!({
            "events": { membership::MEMBER_EVENT_TYPE: 0 },
        }))
        .unwrap()
        .cast_unchecked(),
    );
    let room_id = client
        .create_room(request)
        .await
        .unwrap()
        .room_id()
        .to_owned();
    js.call(serde_json::json!({ "op": "join_room", "room": room_id }));
    let stop = CancellationToken::new();
    keep_syncing(client.clone(), stop.clone());
    client
        .encryption()
        .request_user_identity(&js_user)
        .await
        .unwrap();
    let room = client.get_room(&room_id).unwrap();

    let (call, mut updates) = RtcCall::join(client.clone(), room, CallIntent::Audio)
        .await
        .unwrap();
    let bloat_identity = call.identity();
    let service = super::transport::livekit_service(&client).await.unwrap();
    let joined = js.call(serde_json::json!({
        "op": "rtc_join", "room": room_id, "service": service.advertised,
    }));
    assert_eq!(joined["identity"], js_identity.as_str());

    // Bloat sees matrix-js-sdk's membership (not a Bloat one) and its key.
    let mut seen = Vec::new();
    let js_member = until(&mut updates, &mut seen, "the JS membership", |seen| {
        seen.iter().rev().find_map(|update| match update {
            CallUpdate::Participants(list) => list
                .iter()
                .find(|p| p.identity == js_identity)
                .map(|p| (p.bloat, p.intent.clone())),
            _ => None,
        })
    })
    .await;
    assert_eq!(js_member, (false, Some("audio".to_owned())));
    let from_js = until(&mut updates, &mut seen, "the JS key", |seen| {
        remote_key(seen, &js_identity).cloned()
    })
    .await;

    // matrix-js-sdk sees Bloat's membership, decrypts Bloat's key, and the key
    // it reports for itself is the one Bloat received.
    let own = own_keys(&seen);
    let deadline = std::time::Instant::now() + Duration::from_secs(60);
    let keys = loop {
        let keys = js.call(serde_json::json!({ "op": "rtc_keys" }));
        let has = |identity: &str, key: &MediaKey| {
            keys.as_array().unwrap().iter().any(|entry| {
                entry["identity"] == identity
                    && entry["index"] == u64::from(key.index)
                    && entry["key"] == STANDARD.encode(key.key)
            })
        };
        if own.iter().any(|key| has(&bloat_identity, key)) && has(&js_identity, &from_js) {
            break keys;
        }
        assert!(
            std::time::Instant::now() < deadline,
            "matrix-js-sdk keys: {keys}"
        );
        tokio::time::sleep(Duration::from_millis(200)).await;
    };
    assert!(!keys.as_array().unwrap().is_empty());
    let members = js.call(serde_json::json!({ "op": "rtc_members" }));
    assert!(
        members
            .as_array()
            .unwrap()
            .iter()
            .any(|m| m["user"] == client.user_id().unwrap().as_str()
                && m["device"] == client.device_id().unwrap().as_str()),
        "matrix-js-sdk members: {members}"
    );

    // When matrix-js-sdk leaves, Bloat sees the call empty.
    // Whether matrix-js-sdk saw its leave through within 5 seconds tells a
    // leave it never sent from one Bloat missed.
    let left = js.call(serde_json::json!({ "op": "rtc_leave" }));
    let leaving = format!("the JS member leaving (its leave returned {left})");
    until(&mut updates, &mut seen, &leaving, |seen| {
        matches!(seen.last(), Some(CallUpdate::Participants(list)) if list.is_empty()).then_some(())
    })
    .await;

    call.leave().await;
    js.call(serde_json::json!({ "op": "stop" }));
    stop.cancel();
}

/// Waits until `state` satisfies `done`.
#[cfg(any(target_os = "macos", target_os = "ios"))]
async fn until_state(
    state: &mut tokio::sync::watch::Receiver<super::CallState>,
    what: &str,
    done: impl FnMut(&super::CallState) -> bool,
) {
    let found = tokio::time::timeout(Duration::from_secs(60), async {
        state.wait_for(done).await.map(drop)
    })
    .await;
    match found {
        Ok(result) => result.expect("call state"),
        Err(_) => panic!("timed out waiting for {what}; state {:#?}", *state.borrow()),
    }
}

#[cfg(any(target_os = "macos", target_os = "ios"))]
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "requires the disposable MatrixRTC stack: dart tool/run_native_call_tests.dart"]
async fn calls_fixture_call_sessions_follow_each_other() {
    use super::{CallAudio, CallPhase, CallSession, media};

    let pair = pair("call_erin", "call_frank").await;
    let (erin_client, frank_client) = pair.clients.clone();
    let (erin_room, frank_room) = pair.rooms.clone();
    let erin_user = erin_client.user_id().unwrap().to_string();
    let frank_user = frank_client.user_id().unwrap().to_string();

    // Both speak a tone, so both send audio from the start.
    let erin_source = media::audio_source();
    let frank_source = media::audio_source();
    for (source, frequency) in [(erin_source.clone(), 440.0), (frank_source.clone(), 660.0)] {
        let speaking = pair.stop.child_token();
        tokio::spawn(async move {
            let mut tick = tokio::time::interval(Duration::from_millis(10));
            let mut frame = 0;
            while !speaking.is_cancelled() {
                tick.tick().await;
                let _ = source.capture_frame(&media::tone(frequency, frame)).await;
                frame += 1;
            }
        });
    }
    // Leaving while the call connects ends it without a reason, and leaves
    // no membership behind.
    let early = CallSession::join(
        erin_client.clone(),
        erin_room.clone(),
        CallIntent::Audio,
        CallAudio::Pushed(media::audio_source()),
        pushed_video(test_video_source()),
        &pair.stop,
    )
    .await
    .unwrap();
    assert_eq!(early.watch().borrow().phase, CallPhase::Connecting);
    early.leave().await;
    {
        let ended = early.watch();
        let ended = ended.borrow();
        assert_eq!(ended.phase, CallPhase::Ended);
        assert_eq!(ended.ended_reason, None);
    }
    let gone = tokio::time::timeout(Duration::from_secs(20), async {
        loop {
            let members = membership::members(&erin_room, super::now_ms())
                .await
                .unwrap();
            if members
                .iter()
                .all(|member| member.participant.user_id != erin_user)
            {
                break;
            }
            tokio::time::sleep(Duration::from_millis(200)).await;
        }
    })
    .await;
    assert!(gone.is_ok(), "the early leave removed Erin's membership");

    let erin = CallSession::join(
        erin_client,
        erin_room,
        CallIntent::Audio,
        CallAudio::Pushed(erin_source),
        pushed_video(test_video_source()),
        &pair.stop,
    )
    .await
    .unwrap();
    let frank = CallSession::join(
        frank_client,
        frank_room,
        CallIntent::Audio,
        CallAudio::Pushed(frank_source),
        pushed_video(test_video_source()),
        &pair.stop,
    )
    .await
    .unwrap();
    let mut erin_state = erin.watch();
    let mut frank_state = frank.watch();
    until_state(&mut erin_state, "Erin connected", |state| {
        state.phase == CallPhase::Connected
    })
    .await;
    assert!(erin_state.borrow().microphone);

    let heard = |state: &super::CallState, user: &str, microphone: bool| {
        state.members.iter().any(|member| {
            member.user_id == user && member.connected && member.microphone == microphone
        })
    };
    until_state(&mut erin_state, "Frank connected and unmuted", |state| {
        heard(state, &frank_user, true)
    })
    .await;
    until_state(&mut frank_state, "Erin connected and unmuted", |state| {
        heard(state, &erin_user, true)
    })
    .await;
    assert!(
        erin_state
            .borrow()
            .members
            .iter()
            .all(|member| member.bloat),
        "Bloat devices advertise Bloat"
    );
    until_state(&mut frank_state, "Erin speaking", |state| {
        state
            .members
            .iter()
            .any(|member| member.user_id == erin_user && member.speaking)
    })
    .await;

    // Frank turns his microphone off: Erin sees it, and he is not speaking.
    frank.set_microphone(false).await.unwrap();
    until_state(&mut frank_state, "Frank's own microphone off", |state| {
        !state.microphone && !state.speaking
    })
    .await;
    until_state(&mut erin_state, "Frank muted", |state| {
        heard(state, &frank_user, false)
    })
    .await;
    frank.set_microphone(true).await.unwrap();
    until_state(&mut erin_state, "Frank unmuted again", |state| {
        heard(state, &frank_user, true)
    })
    .await;

    // Frank leaves: his call ends without a reason, and Erin's is empty.
    frank.leave().await;
    {
        let ended = frank.watch();
        let ended = ended.borrow();
        assert_eq!(ended.phase, CallPhase::Ended);
        assert_eq!(ended.ended_reason, None);
        assert!(ended.members.is_empty());
    }
    assert!(frank.set_microphone(false).await.is_err());
    until_state(&mut erin_state, "Frank gone", |state| {
        state.members.is_empty()
    })
    .await;

    // Closing the session (the parent token) ends Erin's call too.
    pair.stop.cancel();
    until_state(&mut erin_state, "Erin's call ended", |state| {
        state.phase == CallPhase::Ended
    })
    .await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "requires the disposable MatrixRTC stack: dart tool/run_native_call_tests.dart"]
async fn calls_fixture_memberships_are_restored_and_end_with_the_room() {
    let pair = pair("call_gina", "call_hank").await;
    let (gina_client, hank_client) = pair.clients.clone();
    let (gina_room, hank_room) = pair.rooms.clone();

    // Bloat's media is always end-to-end encrypted.
    let plain = gina_client
        .create_room(create_room::v3::Request::new())
        .await
        .unwrap();
    let refused = RtcCall::join(gina_client.clone(), plain, CallIntent::Audio)
        .await
        .err()
        .expect("a call in a room without encryption");
    assert_eq!(
        refused.message,
        "Calls are only available in encrypted rooms for now."
    );

    let (gina_call, mut gina_updates) =
        RtcCall::join(gina_client.clone(), gina_room, CallIntent::Audio)
            .await
            .unwrap();
    let (hank_call, mut hank_updates) =
        RtcCall::join(hank_client.clone(), hank_room.clone(), CallIntent::Audio)
            .await
            .unwrap();
    let hank_identity = hank_call.identity();
    let mut seen = Vec::new();
    let present = |identity: String, wanted: bool| {
        move |seen: &[CallUpdate]| {
            seen.iter()
                .rev()
                .find_map(|update| match update {
                    CallUpdate::Participants(list) => {
                        Some(list.iter().any(|p| p.identity == identity))
                    }
                    _ => None,
                })
                .is_some_and(|found| found == wanted)
                .then_some(())
        }
    };
    until(
        &mut gina_updates,
        &mut seen,
        "Hank joining",
        present(hank_identity.clone(), true),
    )
    .await;

    // Hank's membership disappears, as when the server sends his scheduled
    // leave while he cannot restart it: Gina sees him go, and he comes back.
    // As in a real call, his own device has seen the membership first.
    let hank_device = hank_client.device_id().unwrap().to_string();
    for attempt in 0.. {
        let members = membership::members(&hank_room, super::now_ms())
            .await
            .unwrap();
        if members
            .iter()
            .any(|member| member.participant.device_id == hank_device)
        {
            break;
        }
        assert!(attempt < 200, "Hank never saw his own membership");
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    tokio::time::sleep(membership::LEAVE_RESTART + Duration::from_secs(1)).await;
    let key = membership::state_key(
        hank_client.user_id().unwrap().as_str(),
        hank_client.device_id().unwrap().as_str(),
        hank_room.clone_info().room_version(),
    );
    membership::send_leave(&hank_room, &key).await.unwrap();
    until(
        &mut gina_updates,
        &mut seen,
        "Hank's membership going",
        present(hank_identity.clone(), false),
    )
    .await;
    until(
        &mut gina_updates,
        &mut seen,
        "Hank joining again",
        present(hank_identity.clone(), true),
    )
    .await;

    // Hank leaves the room: his call ends with that reason.
    hank_room.leave().await.unwrap();
    let mut hank_seen = Vec::new();
    let reason = until(
        &mut hank_updates,
        &mut hank_seen,
        "Hank's call ending",
        |seen| {
            seen.iter().find_map(|update| match update {
                CallUpdate::Ended(reason) => Some(reason.clone()),
                _ => None,
            })
        },
    )
    .await;
    assert_eq!(reason, "You are no longer in this room.");

    hank_call.leave().await;
    gina_call.leave().await;
    pair.stop.cancel();
}

/// Pushed video for a call: `camera`, and a screen source nothing pushes
/// to.
#[cfg(any(target_os = "macos", target_os = "ios"))]
fn pushed_video(
    camera: livekit::webrtc::video_source::native::NativeVideoSource,
) -> super::CallVideo {
    super::CallVideo::Pushed {
        camera,
        screen: test_video_source(),
    }
}

/// A pushed camera source, as tests use in place of the Mac's camera.
#[cfg(any(target_os = "macos", target_os = "ios"))]
fn test_video_source() -> livekit::webrtc::video_source::native::NativeVideoSource {
    use livekit::webrtc::video_source::{VideoResolution, native::NativeVideoSource};
    NativeVideoSource::new(
        VideoResolution {
            width: VIDEO_WIDTH,
            height: VIDEO_HEIGHT,
        },
        false,
    )
}

#[cfg(any(target_os = "macos", target_os = "ios"))]
const VIDEO_WIDTH: u32 = 640;
#[cfg(any(target_os = "macos", target_os = "ios"))]
const VIDEO_HEIGHT: u32 = 360;
/// The brightness of every pushed pixel, well clear of black.
#[cfg(any(target_os = "macos", target_os = "ios"))]
const VIDEO_LUMA: u8 = 180;

/// What a test video sink has received, as an app's texture would.
#[cfg(any(target_os = "macos", target_os = "ios"))]
#[derive(Default)]
struct Shown {
    references: std::sync::atomic::AtomicI64,
    frames: std::sync::atomic::AtomicU64,
    /// Frames of the pushed brightness and shape, at any simulcast layer.
    bright: std::sync::atomic::AtomicU64,
    /// The widest frame seen: the pushed width once the top layer arrives.
    widest: std::sync::atomic::AtomicUsize,
}

/// A sink block laid out as the app lays it out (see video.rs).
#[cfg(any(target_os = "macos", target_os = "ios"))]
#[repr(C)]
struct TestSinkBlock {
    version: u64,
    context: *const Shown,
    retain: unsafe extern "C" fn(*mut std::ffi::c_void),
    release: unsafe extern "C" fn(*mut std::ffi::c_void),
    push: unsafe extern "C" fn(*mut std::ffi::c_void, *mut std::ffi::c_void),
}

#[cfg(any(target_os = "macos", target_os = "ios"))]
unsafe extern "C" fn test_retain(context: *mut std::ffi::c_void) {
    let shown = unsafe { &*(context as *const Shown) };
    shown
        .references
        .fetch_add(1, std::sync::atomic::Ordering::SeqCst);
}

#[cfg(any(target_os = "macos", target_os = "ios"))]
unsafe extern "C" fn test_release(context: *mut std::ffi::c_void) {
    let shown = unsafe { &*(context as *const Shown) };
    shown
        .references
        .fetch_sub(1, std::sync::atomic::Ordering::SeqCst);
}

#[cfg(any(target_os = "macos", target_os = "ios"))]
unsafe extern "C" fn test_push(context: *mut std::ffi::c_void, buffer: *mut std::ffi::c_void) {
    use objc2_core_video::{
        CVPixelBuffer, CVPixelBufferGetBaseAddressOfPlane, CVPixelBufferGetBytesPerRowOfPlane,
        CVPixelBufferGetHeight, CVPixelBufferGetWidth, CVPixelBufferLockBaseAddress,
        CVPixelBufferLockFlags, CVPixelBufferUnlockBaseAddress,
    };
    use std::sync::atomic::Ordering;
    let shown = unsafe { &*(context as *const Shown) };
    let pixels = unsafe { &*(buffer as *const CVPixelBuffer) };
    shown.frames.fetch_add(1, Ordering::SeqCst);
    let (width, height) = (
        CVPixelBufferGetWidth(pixels),
        CVPixelBufferGetHeight(pixels),
    );
    shown.widest.fetch_max(width, Ordering::SeqCst);
    if width == 0 || width * VIDEO_HEIGHT as usize != height * VIDEO_WIDTH as usize {
        return;
    }
    let read_only = CVPixelBufferLockFlags::ReadOnly;
    if unsafe { CVPixelBufferLockBaseAddress(pixels, read_only) } != 0 {
        return;
    }
    let base = CVPixelBufferGetBaseAddressOfPlane(pixels, 0).cast::<u8>();
    let stride = CVPixelBufferGetBytesPerRowOfPlane(pixels, 0);
    if !base.is_null() {
        let rows = unsafe { std::slice::from_raw_parts(base, stride * height) };
        let total: u64 = rows
            .chunks(stride)
            .flat_map(|row| &row[..width])
            .map(|&luma| u64::from(luma))
            .sum();
        let mean = total / (width * height) as u64;
        if mean.abs_diff(u64::from(VIDEO_LUMA)) < 12 {
            shown.bright.fetch_add(1, Ordering::SeqCst);
        }
    }
    unsafe { CVPixelBufferUnlockBaseAddress(pixels, read_only) };
}

/// A sink block for `shown`, and its address as the app passes it.
#[cfg(any(target_os = "macos", target_os = "ios"))]
fn test_sink(shown: &std::sync::Arc<Shown>) -> (Box<TestSinkBlock>, u64) {
    let block = Box::new(TestSinkBlock {
        version: 1,
        context: std::sync::Arc::as_ptr(shown),
        retain: test_retain,
        release: test_release,
        push: test_push,
    });
    let address = &*block as *const TestSinkBlock as usize as u64;
    (block, address)
}

#[cfg(any(target_os = "macos", target_os = "ios"))]
async fn until_shown(shown: &Shown, what: &str, done: impl Fn(&Shown) -> bool) {
    let found = tokio::time::timeout(Duration::from_secs(60), async {
        while !done(shown) {
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    })
    .await;
    assert!(
        found.is_ok(),
        "timed out waiting for {what}: {} frames, {} bright, widest {}",
        shown.frames.load(std::sync::atomic::Ordering::SeqCst),
        shown.bright.load(std::sync::atomic::Ordering::SeqCst),
        shown.widest.load(std::sync::atomic::Ordering::SeqCst),
    );
}

#[cfg(any(target_os = "macos", target_os = "ios"))]
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "requires the disposable MatrixRTC stack: dart tool/run_native_call_tests.dart"]
async fn calls_fixture_camera_video_reaches_the_other_device() {
    use std::sync::{Arc, atomic::Ordering};

    use livekit::webrtc::{
        prelude::{VideoFrame, VideoRotation},
        video_frame::I420Buffer,
    };

    use super::{CallAudio, CallPhase, CallSession, VideoSink, VideoSource, media};

    let pair = pair("call_ivy", "call_jack").await;
    let (ivy_client, jack_client) = pair.clients.clone();
    let (ivy_room, jack_room) = pair.rooms.clone();
    let ivy_user = ivy_client.user_id().unwrap().to_string();
    let ivy_device = ivy_client.device_id().unwrap().to_string();

    // Ivy's "camera": bright grey frames at 30 fps.
    let camera = test_video_source();
    {
        let camera = camera.clone();
        let filming = pair.stop.child_token();
        tokio::spawn(async move {
            let mut frame = I420Buffer::new(VIDEO_WIDTH, VIDEO_HEIGHT);
            let (y, u, v) = frame.data_mut();
            y.fill(VIDEO_LUMA);
            u.fill(128);
            v.fill(128);
            let frame = VideoFrame {
                rotation: VideoRotation::VideoRotation0,
                timestamp_us: 0,
                frame_metadata: None,
                buffer: frame,
            };
            let mut tick = tokio::time::interval(Duration::from_millis(33));
            while !filming.is_cancelled() {
                tick.tick().await;
                camera.capture_frame(&frame);
            }
        });
    }
    let ivy = Arc::new(
        CallSession::join(
            ivy_client,
            ivy_room,
            CallIntent::Audio,
            CallAudio::Pushed(media::audio_source()),
            pushed_video(camera),
            &pair.stop,
        )
        .await
        .unwrap(),
    );
    let jack = Arc::new(
        CallSession::join(
            jack_client,
            jack_room,
            CallIntent::Audio,
            CallAudio::Pushed(media::audio_source()),
            pushed_video(test_video_source()),
            &pair.stop,
        )
        .await
        .unwrap(),
    );
    let mut ivy_state = ivy.watch();
    let mut jack_state = jack.watch();
    assert!(!ivy_state.borrow().camera, "the camera starts off");
    let ivy_camera = |state: &super::CallState, on: bool| {
        state
            .members
            .iter()
            .any(|member| member.user_id == ivy_user && member.connected && member.camera == on)
    };
    until_state(&mut jack_state, "Ivy connected without a camera", |state| {
        ivy_camera(state, false)
    })
    .await;

    // A view of a camera that is off ends at once, and lets its sink go.
    let none = Arc::new(Shown::default());
    let (block, address) = test_sink(&none);
    jack.show_video(
        ivy_user.clone(),
        ivy_device.clone(),
        VideoSource::Camera,
        unsafe { VideoSink::attach(address) }.unwrap(),
        crate::ffi::accepting_sink(64),
    )
    .await
    .unwrap();
    assert_eq!(none.references.load(Ordering::SeqCst), 0);
    drop(block);

    ivy.set_camera(true).await.unwrap();
    until_state(&mut ivy_state, "Ivy's own camera on", |state| state.camera).await;
    until_state(&mut jack_state, "Ivy's camera seen", |state| {
        ivy_camera(state, true)
    })
    .await;

    // Jack shows Ivy's camera: decrypted, decoded, bright frames of the
    // pushed size. Ivy shows her own.
    let remote = Arc::new(Shown::default());
    let (remote_block, remote_address) = test_sink(&remote);
    let remote_view = tokio::spawn({
        let jack = jack.clone();
        let (user, device) = (ivy_user.clone(), ivy_device.clone());
        let sink = unsafe { VideoSink::attach(remote_address) }.unwrap();
        async move {
            jack.show_video(
                user,
                device,
                VideoSource::Camera,
                sink,
                crate::ffi::accepting_sink(64),
            )
            .await
        }
    });
    let own = Arc::new(Shown::default());
    let (own_block, own_address) = test_sink(&own);
    let own_view = tokio::spawn({
        let ivy = ivy.clone();
        let (user, device) = (ivy_user.clone(), ivy_device.clone());
        let sink = unsafe { VideoSink::attach(own_address) }.unwrap();
        async move {
            ivy.show_video(
                user,
                device,
                VideoSource::Camera,
                sink,
                crate::ffi::accepting_sink(64),
            )
            .await
        }
    });
    let full = |shown: &Shown| {
        shown.bright.load(Ordering::SeqCst) >= 10
            && shown.widest.load(Ordering::SeqCst) == VIDEO_WIDTH as usize
    };
    until_shown(&remote, "Ivy's video at Jack, up to full size", full).await;
    until_shown(&own, "Ivy's own preview", full).await;
    assert_eq!(remote.references.load(Ordering::SeqCst), 1);

    // Ivy turns her camera off: both views end and let their sinks go.
    ivy.set_camera(false).await.unwrap();
    assert!(!ivy_state.borrow_and_update().camera);
    tokio::time::timeout(Duration::from_secs(30), remote_view)
        .await
        .expect("Jack's view ends")
        .unwrap()
        .unwrap();
    tokio::time::timeout(Duration::from_secs(5), own_view)
        .await
        .expect("Ivy's preview ends")
        .unwrap()
        .unwrap();
    assert_eq!(remote.references.load(Ordering::SeqCst), 0);
    assert_eq!(own.references.load(Ordering::SeqCst), 0);
    drop((remote_block, own_block));
    until_state(&mut jack_state, "Ivy's camera gone", |state| {
        ivy_camera(state, false)
    })
    .await;

    ivy.leave().await;
    assert_eq!(ivy.watch().borrow().phase, CallPhase::Ended);
    assert!(ivy.set_camera(true).await.is_err());
    jack.leave().await;
    pair.stop.cancel();
}

/// Pushes bright grey frames into `source` at 30 fps until `stop`.
#[cfg(any(target_os = "macos", target_os = "ios"))]
fn film(source: livekit::webrtc::video_source::native::NativeVideoSource, stop: CancellationToken) {
    use livekit::webrtc::{
        prelude::{VideoFrame, VideoRotation},
        video_frame::I420Buffer,
    };
    tokio::spawn(async move {
        let mut frame = I420Buffer::new(VIDEO_WIDTH, VIDEO_HEIGHT);
        let (y, u, v) = frame.data_mut();
        y.fill(VIDEO_LUMA);
        u.fill(128);
        v.fill(128);
        let frame = VideoFrame {
            rotation: VideoRotation::VideoRotation0,
            timestamp_us: 0,
            frame_metadata: None,
            buffer: frame,
        };
        let mut tick = tokio::time::interval(Duration::from_millis(33));
        while !stop.is_cancelled() {
            tick.tick().await;
            source.capture_frame(&frame);
        }
    });
}

#[cfg(any(target_os = "macos", target_os = "ios"))]
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "requires the disposable MatrixRTC stack: dart tool/run_native_call_tests.dart"]
async fn calls_fixture_a_screen_is_previewed_then_shared() {
    use std::sync::{Arc, atomic::Ordering};

    use livekit::webrtc::video_source::{VideoResolution, native::NativeVideoSource};

    use super::{CallAudio, CallSession, CallVideo, ScreenShare, VideoSink, VideoSource, media};

    let pair = pair("call_kim", "call_leo").await;
    let (kim_client, leo_client) = pair.clients.clone();
    let (kim_room, leo_room) = pair.rooms.clone();
    let kim_user = kim_client.user_id().unwrap().to_string();
    let kim_device = kim_client.device_id().unwrap().to_string();

    // Kim's "screen": bright grey frames, as a screencast.
    let screen = NativeVideoSource::new(
        VideoResolution {
            width: VIDEO_WIDTH,
            height: VIDEO_HEIGHT,
        },
        true,
    );
    film(screen.clone(), pair.stop.child_token());
    let kim = Arc::new(
        CallSession::join(
            kim_client,
            kim_room,
            CallIntent::Audio,
            CallAudio::Pushed(media::audio_source()),
            CallVideo::Pushed {
                camera: test_video_source(),
                screen,
            },
            &pair.stop,
        )
        .await
        .unwrap(),
    );
    let leo = Arc::new(
        CallSession::join(
            leo_client,
            leo_room,
            CallIntent::Audio,
            CallAudio::Pushed(media::audio_source()),
            pushed_video(test_video_source()),
            &pair.stop,
        )
        .await
        .unwrap(),
    );
    let mut kim_state = kim.watch();
    let mut leo_state = leo.watch();
    let kim_shares = |state: &super::CallState, on: bool| {
        state
            .members
            .iter()
            .any(|member| member.user_id == kim_user && member.connected && member.screen == on)
    };
    until_state(&mut leo_state, "Kim connected, not sharing", |state| {
        kim_shares(state, false)
    })
    .await;
    assert!(kim.share_screen().await.is_err(), "nothing picked yet");

    // The preview shows only on Kim's device.
    assert!(kim.preview_screen().await.unwrap());
    until_state(&mut kim_state, "Kim previewing", |state| {
        state.screen == ScreenShare::Preview
    })
    .await;
    let show = |call: &Arc<CallSession>, shown: &Arc<Shown>| {
        // The block is read when the sink attaches; the context outlives it.
        let (block, address) = test_sink(shown);
        let sink = unsafe { VideoSink::attach(address) }.unwrap();
        drop(block);
        let call = call.clone();
        let (user, device) = (kim_user.clone(), kim_device.clone());
        tokio::spawn(async move {
            call.show_video(
                user,
                device,
                VideoSource::Screen,
                sink,
                crate::ffi::accepting_sink(64),
            )
            .await
        })
    };
    let full = |shown: &Shown| {
        shown.bright.load(Ordering::SeqCst) >= 10
            && shown.widest.load(Ordering::SeqCst) == VIDEO_WIDTH as usize
    };
    let preview = Arc::new(Shown::default());
    let preview_view = show(&kim, &preview);
    until_shown(&preview, "Kim's preview", full).await;
    tokio::time::sleep(Duration::from_secs(3)).await;
    assert!(
        kim_shares(&leo_state.borrow(), false),
        "a preview is not shared"
    );

    // Shared: Leo sees it, decrypted and decoded at full size.
    kim.share_screen().await.unwrap();
    until_state(&mut kim_state, "Kim sharing", |state| {
        state.screen == ScreenShare::Sharing
    })
    .await;
    until_state(&mut leo_state, "Kim's screen seen", |state| {
        kim_shares(state, true)
    })
    .await;
    let remote = Arc::new(Shown::default());
    let remote_view = show(&leo, &remote);
    until_shown(&remote, "Kim's screen at Leo", full).await;

    // Stopping ends both views and lets their sinks go.
    kim.stop_screen().await.unwrap();
    assert_eq!(kim_state.borrow_and_update().screen, ScreenShare::Off);
    for (view, what) in [(preview_view, "Kim's preview"), (remote_view, "Leo's view")] {
        tokio::time::timeout(Duration::from_secs(30), view)
            .await
            .unwrap_or_else(|_| panic!("{what} ends"))
            .unwrap()
            .unwrap();
    }
    assert_eq!(preview.references.load(Ordering::SeqCst), 0);
    assert_eq!(remote.references.load(Ordering::SeqCst), 0);
    until_state(&mut leo_state, "Kim's screen gone", |state| {
        kim_shares(state, false)
    })
    .await;
    kim.leave().await;
    leo.leave().await;
    pair.stop.cancel();
}
