// Bloat: streamed attachments retain their SDK queue ownership across restart.
// SPDX-License-Identifier: Apache-2.0

use std::time::Duration;

use matrix_sdk_test::{JoinedRoomBuilder, SyncResponseBuilder};
use ruma::room_id;
use serde_json::json;
use wiremock::{
    Mock, ResponseTemplate,
    matchers::{method, path_regex},
};

use crate::{
    attachment::AttachmentConfig,
    test_utils::{set_client_session, test_client_builder},
};

#[tokio::test]
async fn streamed_queue_survives_restart_gc_then_uploads_exact_bytes() {
    let server = wiremock::MockServer::start().await;
    let directory = tempfile::tempdir().unwrap();
    let room_id = room_id!("!durable:example.org");
    let size = 2 * 262_144 + 17;
    Mock::given(method("GET"))
        .and(path_regex("/_matrix/.*/config"))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({"m.upload.size": size + 1})))
        .mount(&server)
        .await;
    Mock::given(method("GET"))
        .and(path_regex("/_matrix/client/.*/state/m.room.encryption"))
        .respond_with(
            ResponseTemplate::new(404)
                .set_body_json(json!({"errcode":"M_NOT_FOUND","error":"unencrypted"})),
        )
        .mount(&server)
        .await;
    Mock::given(method("POST"))
        .and(path_regex("/_matrix/media/.*/upload"))
        .respond_with(
            ResponseTemplate::new(200)
                .set_body_json(json!({"content_uri":"mxc://example.org/durable"})),
        )
        .expect(1)
        .mount(&server)
        .await;
    Mock::given(method("PUT"))
        .and(path_regex("/_matrix/client/.*/send/m.room.message/"))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({"event_id":"$uploaded"})))
        .expect(1)
        .mount(&server)
        .await;

    let (source, orphan, transaction) = {
        let client = test_client_builder(Some(server.uri()))
            .sqlite_store(directory.path(), Some("synthetic-stream-queue-key"))
            .build()
            .await
            .unwrap();
        set_client_session(&client).await;
        client.send_queue().set_enabled(false).await;
        client
            .base_client()
            .receive_sync_response(
                SyncResponseBuilder::new()
                    .add_joined_room(JoinedRoomBuilder::new(room_id))
                    .build_sync_response(),
            )
            .await
            .unwrap();
        let media = client.media();
        let source = media.begin_chunked_upload(size as u64).await.unwrap();
        for offset in (0..size).step_by(262_144) {
            media
                .write_chunked_upload(
                    &source,
                    offset as u64,
                    vec![0x5a; (size - offset).min(262_144)],
                )
                .await
                .unwrap();
        }
        media.finish_chunked_upload(&source).await.unwrap();
        let orphan = media.begin_chunked_upload(1).await.unwrap();
        media
            .write_chunked_upload(&orphan, 0, vec![9])
            .await
            .unwrap();
        media.finish_chunked_upload(&orphan).await.unwrap();
        let queue = client.get_room(room_id).unwrap().send_queue();
        let handle = queue
            .send_attachment_from_cache(
                "saved.bin",
                mime::APPLICATION_OCTET_STREAM,
                source.clone(),
                AttachmentConfig::new(),
            )
            .await
            .unwrap();
        assert!(
            queue
                .send_attachment_from_cache(
                    "duplicate.bin",
                    mime::APPLICATION_OCTET_STREAM,
                    source.clone(),
                    AttachmentConfig::new()
                )
                .await
                .is_err()
        );
        assert_eq!(
            media.chunked_media_size(&source).await.unwrap(),
            Some(size as u64)
        );
        assert_eq!(queue.subscribe().await.unwrap().0.len(), 1);
        (source, orphan, handle.transaction_id)
    };

    // A fresh SDK client runs the cross-store garbage collector before restore.
    // The durable queue reference must retain its claimed media, while a sealed
    // object never handed to the queue must be reclaimed.
    let client = test_client_builder(Some(server.uri()))
        .sqlite_store(directory.path(), Some("synthetic-stream-queue-key"))
        .build()
        .await
        .unwrap();
    client.send_queue().set_enabled(false).await;
    set_client_session(&client).await;
    assert_eq!(
        client.media().chunked_media_size(&source).await.unwrap(),
        Some(size as u64)
    );
    assert_eq!(
        client.media().chunked_media_size(&orphan).await.unwrap(),
        None
    );
    assert_eq!(
        client
            .media()
            .read_chunked_media(&source, (size - 17) as u64, 17)
            .await
            .unwrap(),
        Some(vec![0x5a; 17])
    );
    let queue = client.get_room(room_id).unwrap().send_queue();
    let echoes = queue.subscribe().await.unwrap().0;
    assert_eq!(echoes.len(), 1);
    assert_eq!(echoes[0].transaction_id, transaction);
    client.send_queue().set_enabled(true).await;
    tokio::time::timeout(Duration::from_secs(15), async {
        while queue.has_pending_requests().await.unwrap() {
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    })
    .await
    .unwrap();
    let requests = server.received_requests().await.unwrap();
    let upload = requests
        .iter()
        .find(|request| request.method == "POST" && request.url.path().ends_with("/upload"))
        .unwrap();
    assert_eq!(upload.body.len(), size);
    assert!(upload.body.iter().all(|byte| *byte == 0x5a));
    assert_eq!(
        client.media().chunked_media_size(&source).await.unwrap(),
        None
    );
}
