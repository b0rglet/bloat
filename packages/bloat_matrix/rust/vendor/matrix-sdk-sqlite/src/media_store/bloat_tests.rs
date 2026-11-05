// Bloat regression coverage for this crate.
// SPDX-License-Identifier: Apache-2.0

use super::*;
use matrix_sdk_base::media::MediaFormat;
use matrix_sdk_test::async_test;
use ruma::{events::room::MediaSource, mxc_uri};

fn encrypted() -> MediaRequestParameters {
    let file = serde_json::from_value(serde_json::json!({
        "url": "mxc://example.test/shared",
        "key": {"kty":"oct","key_ops":["encrypt","decrypt"],"alg":"A256CTR","k":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","ext":true},
        "iv":"AAAAAAAAAAAAAAAAAAAAAA",
        "hashes":{"sha256":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"},
        "v":"v2"
    })).unwrap();
    MediaRequestParameters {
        source: MediaSource::Encrypted(Box::new(file)),
        format: MediaFormat::File,
    }
}

fn changed(request: &MediaRequestParameters, field: &str) -> MediaRequestParameters {
    let MediaSource::Encrypted(file) = &request.source else {
        unreachable!()
    };
    let mut json = serde_json::to_value(file).unwrap();
    match field {
        "iv" => json["iv"] = "AQAAAAAAAAAAAAAAAAAAAA".into(),
        "hash" => json["hashes"]["sha256"] = "AQAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA".into(),
        "key" => json["key"]["k"] = "AQAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA".into(),
        _ => unreachable!(),
    }
    MediaRequestParameters {
        source: MediaSource::Encrypted(Box::new(serde_json::from_value(json).unwrap())),
        format: MediaFormat::File,
    }
}

#[async_test]
async fn test_source_metadata_survives_reopen_and_uri_removal_covers_all_variants() {
    let root = tempfile::tempdir().unwrap();
    let store = SqliteMediaStore::open(root.path(), Some("synthetic-test-store-secret"))
        .await
        .unwrap();
    let original = encrypted();
    store
        .add_media_content(
            &original,
            b"original".to_vec(),
            IgnoreMediaRetentionPolicy::No,
        )
        .await
        .unwrap();
    let variants = [
        changed(&original, "key"),
        changed(&original, "iv"),
        changed(&original, "hash"),
    ];
    for (index, request) in variants.iter().enumerate() {
        assert!(store.get_media_content(request).await.unwrap().is_none());
        store
            .add_media_content(request, vec![index as u8], IgnoreMediaRetentionPolicy::No)
            .await
            .unwrap();
    }
    let plain = MediaRequestParameters {
        source: MediaSource::Plain(original.uri().to_owned()),
        format: MediaFormat::File,
    };
    assert!(store.get_media_content(&plain).await.unwrap().is_none());
    store.close().await.unwrap();
    let reopened = SqliteMediaStore::open(root.path(), Some("synthetic-test-store-secret"))
        .await
        .unwrap();
    assert_eq!(
        reopened
            .get_media_content(&original)
            .await
            .unwrap()
            .unwrap(),
        b"original"
    );
    for (index, request) in variants.iter().enumerate() {
        assert_eq!(
            reopened.get_media_content(request).await.unwrap().unwrap(),
            vec![index as u8]
        );
    }
    reopened.remove_media_content(&variants[0]).await.unwrap();
    assert!(
        reopened
            .get_media_content(&variants[0])
            .await
            .unwrap()
            .is_none()
    );
    assert!(
        reopened
            .get_media_content(&original)
            .await
            .unwrap()
            .is_some()
    );
    reopened
        .remove_media_content_for_uri(original.uri())
        .await
        .unwrap();
    for request in std::iter::once(&original).chain(variants.iter()) {
        assert!(reopened.get_media_content(request).await.unwrap().is_none());
    }
}

async fn insert_legacy(store: &SqliteMediaStore, request: &MediaRequestParameters, bytes: &[u8]) {
    let uri = store.encode_key(keys::MEDIA, request.source.unique_key());
    let format = store.encode_key(keys::MEDIA, request.format.unique_key());
    let data = store.encode_value(bytes.to_vec()).unwrap();
    store.write().await.unwrap().execute(
        "INSERT INTO media (uri, format, data, last_access, ignore_policy) VALUES (?, ?, ?, 1, 1)",
        (uri, format, data),
    ).await.unwrap();
}

#[async_test]
async fn test_legacy_remote_bytes_are_not_trusted_and_local_uploads_keep_their_bytes() {
    let root = tempfile::tempdir().unwrap();
    let store = SqliteMediaStore::open(root.path(), Some("synthetic-test-store-secret"))
        .await
        .unwrap();
    let remote = encrypted();
    insert_legacy(&store, &remote, b"legacy unbound plaintext").await;
    assert!(store.get_media_content(&remote).await.unwrap().is_none());
    let plain = MediaRequestParameters {
        source: MediaSource::Plain(remote.uri().to_owned()),
        format: MediaFormat::File,
    };
    assert!(store.get_media_content(&plain).await.unwrap().is_none());
    let local = MediaRequestParameters {
        source: MediaSource::Plain(mxc_uri!("mxc://send-queue.localhost/queued").to_owned()),
        format: MediaFormat::File,
    };
    insert_legacy(&store, &local, b"unsent upload").await;
    assert_eq!(
        store.get_media_content(&local).await.unwrap().unwrap(),
        b"unsent upload"
    );
    store.replace_media_key(&local, &remote).await.unwrap();
    assert!(store.get_media_content(&local).await.unwrap().is_none());
    assert_eq!(
        store.get_media_content(&remote).await.unwrap().unwrap(),
        b"unsent upload"
    );
    assert!(
        store
            .get_media_content(&changed(&remote, "iv"))
            .await
            .unwrap()
            .is_none()
    );
}

#[async_test]
async fn test_concurrent_source_variants_cannot_overwrite_each_other() {
    let root = tempfile::tempdir().unwrap();
    let store = SqliteMediaStore::open(root.path(), None).await.unwrap();
    let original = encrypted();
    let variant = changed(&original, "iv");
    let (a, b) = tokio::join!(
        store.add_media_content(&original, b"first".to_vec(), IgnoreMediaRetentionPolicy::No),
        store.add_media_content(&variant, b"second".to_vec(), IgnoreMediaRetentionPolicy::No),
    );
    a.unwrap();
    b.unwrap();
    assert_eq!(
        store.get_media_content(&original).await.unwrap().unwrap(),
        b"first"
    );
    assert_eq!(
        store.get_media_content(&variant).await.unwrap().unwrap(),
        b"second"
    );
}
