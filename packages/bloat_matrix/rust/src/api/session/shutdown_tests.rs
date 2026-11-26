use super::*;
use matrix_sdk::config::RequestConfig;
use std::{io::Write, net::TcpListener, sync::atomic::AtomicUsize};

/// Real SDK OAuth refresh, including its detached response-processing task.
#[tokio::test]
async fn shutdown_barrier_settles_detached_oauth_and_can_resume_or_commit() {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    listener.set_nonblocking(true).unwrap();
    let origin = format!("http://{}", listener.local_addr().unwrap());
    let stop = Arc::new(AtomicBool::new(false));
    let calls = Arc::new(AtomicUsize::new(0));
    let (accepted_tx, accepted_rx) = tokio::sync::oneshot::channel();
    let (release_tx, release_rx) = std::sync::mpsc::channel();
    let thread_stop = stop.clone();
    let thread_calls = calls.clone();
    let issuer = origin.clone();
    let worker = std::thread::spawn(move || {
        let mut accepted = Some(accepted_tx);
        while !thread_stop.load(Ordering::SeqCst) {
            let (mut socket, _) = match listener.accept() {
                Ok(value) => value,
                Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => {
                    std::thread::sleep(Duration::from_millis(2));
                    continue;
                }
                Err(error) => panic!("Owned OAuth fixture failed: {error}"),
            };
            // Darwin can inherit the listener's O_NONBLOCK on accepted sockets.
            // The synchronous request reader uses a timeout, so it must block
            // until request bytes arrive rather than racing the client's write.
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
            let (status, body) = if target.ends_with("/auth_metadata") {
                (200, serde_json::json!({
                    "issuer": format!("{issuer}/"),
                    "authorization_endpoint": format!("{issuer}/authorize"),
                    "token_endpoint": format!("{issuer}/token"),
                    "jwks_uri": format!("{issuer}/jwks"),
                    "revocation_endpoint": format!("{issuer}/revoke"),
                    "account_management_uri": format!("{issuer}/account"),
                    "response_types_supported": ["code"],
                    "grant_types_supported": ["authorization_code", "refresh_token"],
                    "code_challenge_methods_supported": ["S256"],
                    "token_endpoint_auth_methods_supported": ["none"],
                    "scopes_supported": ["openid", "urn:matrix:client:api:*", "urn:matrix:client:device:*"]
                }).to_string())
            } else if target == "/token" {
                let index = thread_calls.fetch_add(1, Ordering::SeqCst) + 1;
                if let Some(signal) = accepted.take() {
                    let _ = signal.send(());
                    release_rx.recv_timeout(Duration::from_secs(10)).unwrap();
                }
                (
                    200,
                    serde_json::json!({"access_token":format!("access-{index}"),
                    "refresh_token":format!("refresh-{index}"), "token_type":"Bearer",
                    "expires_in":60})
                    .to_string(),
                )
            } else {
                (404, r#"{"errcode":"M_NOT_FOUND"}"#.to_owned())
            };
            let _ = write!(
                socket,
                "HTTP/1.1 {status} Fixture\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                body.len()
            );
        }
    });
    let client = Client::builder()
        .homeserver_url(&origin)
        .server_versions([matrix_sdk::ruma::api::MatrixVersion::V1_11])
        .handle_refresh_tokens()
        .with_encryption_settings(matrix_sdk::encryption::EncryptionSettings {
            auto_enable_cross_signing: false,
            auto_enable_backups: false,
            ..Default::default()
        })
        .request_config(
            RequestConfig::new()
                .retry_limit(0)
                .timeout(Duration::from_secs(4)),
        )
        .build()
        .await
        .unwrap();
    let saved = serde_json::json!({"kind":"OAuth", "session":{
        "client_id":"synthetic-client", "user":{"user_id":"@fixture:localhost",
        "device_id":"FIXTURE", "access_token":"access-0", "refresh_token":"refresh-0"}
    }});
    client
        .restore_session(super::super::auth::decode_session(&saved.to_string()).unwrap())
        .await
        .unwrap();
    let session = Arc::new(ChatSession::from_client(client.clone()).await.unwrap());
    let view = session.timeline_view().unwrap();
    assert!(matches!(
        view.prepare_shutdown().await,
        Err(CoreError {
            kind: CoreErrorKind::InvalidInput,
            ..
        })
    ));
    view.shutdown().await;
    assert!(session.ensure_open().is_ok());
    let refreshing_client = client.clone();
    let mut refresh = tokio::spawn(async move { refreshing_client.refresh_access_token().await });
    tokio::select! {
        result = accepted_rx => result.unwrap(),
        result = &mut refresh => panic!("SDK OAuth fixture failed before its token request: {result:?}"),
        _ = tokio::time::sleep(Duration::from_secs(8)) => panic!("Owned OAuth fixture did not receive token request"),
    }
    refresh.abort(); // The SDK deliberately keeps OAuth processing alive.
    let _ = refresh.await;
    let closing_owner = session.clone();
    let closing = tokio::spawn(async move { closing_owner.prepare_shutdown().await });
    tokio::time::sleep(Duration::from_millis(30)).await;
    assert!(
        !closing.is_finished(),
        "Final record must wait for detached refresh processing"
    );
    release_tx.send(()).unwrap();
    let final_record = tokio::time::timeout(Duration::from_secs(8), closing)
        .await
        .unwrap()
        .unwrap()
        .unwrap();
    let state: serde_json::Value = serde_json::from_str(&final_record.session_json).unwrap();
    assert_eq!(state["session"]["user"]["refresh_token"], "refresh-1");
    let waiting_client = client.clone();
    let waiting = tokio::spawn(async move { waiting_client.refresh_access_token().await });
    tokio::time::sleep(Duration::from_millis(20)).await;
    assert!(!waiting.is_finished());
    session.cancel_shutdown().await; // Simulate a failed OS credential write.
    tokio::time::timeout(Duration::from_secs(8), waiting)
        .await
        .unwrap()
        .unwrap()
        .unwrap();
    assert_eq!(calls.load(Ordering::SeqCst), 2);
    let record = session.prepare_shutdown().await.unwrap();
    let state: serde_json::Value = serde_json::from_str(&record.session_json).unwrap();
    assert_eq!(state["session"]["user"]["refresh_token"], "refresh-2");
    session.shutdown().await;
    assert!(client.refresh_access_token().await.is_err());
    assert_eq!(
        calls.load(Ordering::SeqCst),
        2,
        "Committed shutdown cannot rotate again"
    );
    stop.store(true, Ordering::SeqCst);
    worker.join().unwrap();
}

/// Sign-out is complete once the server has revoked the token, or reports
/// that it was already invalid. A store that cannot be closed in time, which
/// only Windows can report, must not turn that into a failure: the caller
/// would keep, and save again, a session whose token no longer works.
#[tokio::test]
async fn logout_is_complete_once_the_token_is_revoked_even_if_the_store_does_not_close() {
    for (status, body, revoked) in [
        (200, "{}", true),
        (
            401,
            r#"{"errcode":"M_UNKNOWN_TOKEN","error":"Unknown token"}"#,
            true,
        ),
        (
            500,
            r#"{"errcode":"M_UNKNOWN","error":"Internal error"}"#,
            false,
        ),
    ] {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        listener.set_nonblocking(true).unwrap();
        let origin = format!("http://{}", listener.local_addr().unwrap());
        let stop = Arc::new(AtomicBool::new(false));
        let calls = Arc::new(AtomicUsize::new(0));
        let (thread_stop, thread_calls) = (stop.clone(), calls.clone());
        let worker = std::thread::spawn(move || {
            while !thread_stop.load(Ordering::SeqCst) {
                let (mut socket, _) = match listener.accept() {
                    Ok(value) => value,
                    Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => {
                        std::thread::sleep(Duration::from_millis(2));
                        continue;
                    }
                    Err(error) => panic!("Owned sign-out fixture failed: {error}"),
                };
                socket.set_nonblocking(false).unwrap();
                let request = super::tests::receive_http_request(&mut socket);
                let text = String::from_utf8_lossy(&request);
                let target = text.split_whitespace().nth(1).unwrap();
                let (status, body) = if target.ends_with("/logout") {
                    thread_calls.fetch_add(1, Ordering::SeqCst);
                    (status, body)
                } else {
                    (404, r#"{"errcode":"M_NOT_FOUND"}"#)
                };
                let _ = write!(
                    socket,
                    "HTTP/1.1 {status} Fixture\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                    body.len()
                );
            }
        });
        let client = Client::builder()
            .homeserver_url(&origin)
            .server_versions([matrix_sdk::ruma::api::MatrixVersion::V1_11])
            .with_encryption_settings(matrix_sdk::encryption::EncryptionSettings {
                auto_enable_cross_signing: false,
                auto_enable_backups: false,
                ..Default::default()
            })
            .request_config(
                RequestConfig::new()
                    .retry_limit(0)
                    .timeout(Duration::from_secs(4)),
            )
            .build()
            .await
            .unwrap();
        client
            .restore_session(matrix_sdk::authentication::matrix::MatrixSession {
                meta: matrix_sdk::SessionMeta {
                    user_id: matrix_sdk::ruma::UserId::parse("@fixture:localhost").unwrap(),
                    device_id: "FIXTURE".into(),
                },
                tokens: matrix_sdk::authentication::SessionTokens {
                    access_token: "synthetic-sign-out-token".to_owned(),
                    refresh_token: None,
                },
            })
            .await
            .unwrap();
        let session = ChatSession::from_client(client).await.unwrap();
        session.fail_store_close.store(true, Ordering::SeqCst);

        let result = session.logout().await;
        assert_eq!(calls.load(Ordering::SeqCst), 1, "status {status}");
        if revoked {
            assert!(
                result.is_ok(),
                "status {status}: a revoked session was reported as still signed in"
            );
            assert!(
                session.stop.is_cancelled() && session.ensure_open().is_err(),
                "status {status}: the session kept running after sign-out"
            );
        } else {
            assert!(
                matches!(
                    result,
                    Err(CoreError {
                        kind: CoreErrorKind::Network,
                        retryable: true,
                        ..
                    })
                ),
                "status {status}: a refused sign-out was not reported"
            );
            assert!(
                !session.stop.is_cancelled() && session.ensure_open().is_ok(),
                "status {status}: a refused sign-out closed the session"
            );
        }
        // The forced failure is real: an ordinary checked shutdown reports it.
        assert!(matches!(
            session.try_shutdown().await,
            Err(CoreError {
                kind: CoreErrorKind::Storage,
                ..
            })
        ));
        stop.store(true, Ordering::SeqCst);
        worker.join().unwrap();
    }
}
