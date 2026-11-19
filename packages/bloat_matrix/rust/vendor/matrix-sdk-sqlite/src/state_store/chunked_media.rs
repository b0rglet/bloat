// Bloat: durable send-queue references for protected staging cleanup.
// SPDX-License-Identifier: Apache-2.0

use super::*;
use matrix_sdk_base::media::{MediaFormat, MediaRequestParameters};
use ruma::{OwnedMxcUri, events::room::MediaSource};

impl SqliteStateStore {
    /// Enumerate every durable media owner before startup garbage collection.
    /// Dependent-only rooms are included; a decoding/storage failure aborts
    /// enumeration so callers can preserve staged data instead of guessing.
    pub async fn chunked_media_references(&self) -> Result<Vec<MediaRequestParameters>> {
        let this = self.clone();
        self.read()
            .await?
            .with_transaction::<_, Error, _>(move |txn| {
                let mut references = Vec::new();
                let local_file = |id: &TransactionId| MediaRequestParameters {
                    source: MediaSource::Plain(OwnedMxcUri::from(format!(
                        "mxc://send-queue.localhost/{id}"
                    ))),
                    format: MediaFormat::File,
                };
                let mut main = txn.prepare("SELECT content FROM send_queue_events")?;
                let mut rows = main.query(())?;
                while let Some(row) = rows.next()? {
                    let data: Vec<u8> = row.get(0)?;
                    if let QueuedRequestKind::MediaUpload { cache_key, .. } =
                        this.deserialize_json(&data)?
                    {
                        references.push(cache_key);
                    }
                }
                let mut dependent =
                    txn.prepare("SELECT content FROM dependent_send_queue_events")?;
                let mut rows = dependent.query(())?;
                while let Some(row) = rows.next()? {
                    let data: Vec<u8> = row.get(0)?;
                    // Unknown future variants must fail collection rather than
                    // allow their potentially owned media to be garbage collected.
                    #[allow(unreachable_patterns)]
                    match this.deserialize_json::<DependentQueuedRequestKind>(&data)? {
                        DependentQueuedRequestKind::UploadFileOrThumbnail { cache_key, .. } => {
                            references.push(cache_key)
                        }
                        DependentQueuedRequestKind::FinishUpload {
                            file_upload,
                            thumbnail_info,
                            ..
                        } => {
                            references.push(local_file(&file_upload));
                            if let Some(thumbnail) = thumbnail_info {
                                references.push(local_file(&thumbnail.txn));
                            }
                        }
                        #[cfg(feature = "unstable-msc4274")]
                        DependentQueuedRequestKind::FinishGallery { item_infos, .. } => {
                            for item in item_infos {
                                references.push(local_file(&item.file_upload));
                                if let Some(thumbnail) = item.thumbnail_info {
                                    references.push(local_file(&thumbnail.txn));
                                }
                            }
                        }
                        DependentQueuedRequestKind::EditEvent { .. }
                        | DependentQueuedRequestKind::RedactEvent
                        | DependentQueuedRequestKind::RedactEventWithReason { .. }
                        | DependentQueuedRequestKind::ReactEvent { .. } => {}
                        _ => {
                            return Err(Error::InvalidData {
                                details: "Unrecognized queued media owner; preserving staged files"
                                    .into(),
                            });
                        }
                    }
                }
                Ok(references)
            })
            .await
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use matrix_sdk_base::media::UniqueKey as _;
    use matrix_sdk_base::store::FinishUploadThumbnailInfo;
    use matrix_sdk_test::async_test;
    use ruma::{events::room::message::RoomMessageEventContent, room_id};

    fn request(id: &str) -> MediaRequestParameters {
        MediaRequestParameters {
            source: MediaSource::Plain(OwnedMxcUri::from(format!(
                "mxc://send-queue.localhost/{id}"
            ))),
            format: MediaFormat::File,
        }
    }

    #[async_test]
    async fn test_references_cover_primary_and_dependent_only_rooms() {
        let root = tempfile::tempdir().unwrap();
        let store = SqliteStateStore::open(root.path(), Some("synthetic-test-passphrase"))
            .await
            .unwrap();
        let room = room_id!("!queued:test");
        let dependent = room_id!("!dependent:test");
        let timestamp = MilliSecondsSinceUnixEpoch::now();
        store
            .save_send_queue_request(
                room,
                "primary".into(),
                timestamp,
                QueuedRequestKind::MediaUpload {
                    content_type: "application/octet-stream".into(),
                    cache_key: request("primary"),
                    thumbnail_source: None,
                    related_to: "event".into(),
                    #[cfg(feature = "unstable-msc4274")]
                    accumulated: Vec::new(),
                },
                0,
            )
            .await
            .unwrap();
        store
            .save_dependent_queued_request(
                dependent,
                "parent".into(),
                ChildTransactionId::new(),
                timestamp,
                DependentQueuedRequestKind::UploadFileOrThumbnail {
                    content_type: "application/octet-stream".into(),
                    cache_key: request("dependent"),
                    related_to: "event".into(),
                    parent_is_thumbnail_upload: true,
                },
            )
            .await
            .unwrap();
        store
            .save_dependent_queued_request(
                dependent,
                "parent".into(),
                ChildTransactionId::new(),
                timestamp,
                DependentQueuedRequestKind::FinishUpload {
                    local_echo: Box::new(RoomMessageEventContent::text_plain("fixture")),
                    file_upload: "finish".into(),
                    thumbnail_info: Some(FinishUploadThumbnailInfo {
                        txn: "thumbnail".into(),
                        width: None,
                        height: None,
                    }),
                    extra_content: None,
                },
            )
            .await
            .unwrap();
        assert_eq!(
            store.load_rooms_with_unsent_requests().await.unwrap(),
            [room.to_owned()]
        );
        let mut references = store
            .chunked_media_references()
            .await
            .unwrap()
            .into_iter()
            .map(|request| request.source.unique_key())
            .collect::<Vec<_>>();
        references.sort();
        assert_eq!(
            references,
            ["dependent", "finish", "primary", "thumbnail"]
                .map(|id| format!("mxc://send-queue.localhost/{id}"))
        );
        // Fail closed on a corrupted/unsupported queue payload: never convert
        // a partial enumeration into authorization to delete protected media.
        let corrupt = store
            .serialize_json(&serde_json::json!({"UnknownFutureOwner": {}}))
            .unwrap();
        store
            .write()
            .await
            .unwrap()
            .execute(
                "UPDATE dependent_send_queue_events SET content = ?",
                (corrupt,),
            )
            .await
            .unwrap();
        assert!(store.chunked_media_references().await.is_err());
    }
}
