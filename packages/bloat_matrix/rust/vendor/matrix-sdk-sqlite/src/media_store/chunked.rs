// Bloat: bounded encrypted attachment staging in the SDK-owned media cache.
// SPDX-License-Identifier: Apache-2.0

use super::*;

const MAX_CHUNK: usize = 256 * 1024;

fn invalid(message: &str) -> Error {
    Error::InvalidData {
        details: message.to_owned(),
    }
}

impl SqliteMediaStore {
    fn require_chunk_encryption(&self) -> Result<()> {
        if self.store_cipher.is_none() {
            return Err(invalid("Chunked media requires an encrypted store"));
        }
        Ok(())
    }

    /// Begin a protected attachment. Existing content at this request is never
    /// overwritten. The caller owns cancellation until `finish_chunked` makes
    /// it available to readers and the persistent send queue.
    ///
    /// Bloat holds its account lease while this store is open. A fresh open
    /// removes unfinished staging left by an earlier process.
    pub async fn begin_chunked(
        &self,
        request: &MediaRequestParameters,
        expected_size: Option<u64>,
    ) -> Result<()> {
        self.require_chunk_encryption()?;
        let expected = expected_size
            .map(i64::try_from)
            .transpose()
            .map_err(|_| invalid("Attachment size cannot be represented by the media store"))?;
        let uri = self.encode_key(keys::MEDIA, request.source.unique_key());
        let format = self.encode_key(keys::MEDIA, media_format_key(request)?);
        let empty = self.encode_value(Vec::<u8>::new())?;
        let timestamp = time_to_timestamp(SystemTime::now());
        self.write().await?.with_transaction::<_, Error, _>(move |txn| {
            txn.execute(
                "INSERT INTO media(uri, format, data, last_access, ignore_policy) VALUES (?, ?, ?, ?, TRUE)",
                (&uri, &format, empty, timestamp),
            )?;
            txn.execute(
                "INSERT INTO media_chunked(uri, format, expected_size) VALUES (?, ?, ?)",
                (uri, format, expected),
            )?;
            Ok(())
        }).await
    }

    /// Append at most 256 KiB at the exact next offset. A rejected append leaves
    /// the previously staged bytes intact; retries cannot duplicate a chunk.
    pub async fn write_chunked(
        &self,
        request: &MediaRequestParameters,
        offset: u64,
        data: Vec<u8>,
    ) -> Result<()> {
        self.require_chunk_encryption()?;
        if data.is_empty() || data.len() > MAX_CHUNK {
            return Err(invalid("Attachment chunks must contain 1 to 262144 bytes"));
        }
        let size = data.len() as u64;
        let next = offset
            .checked_add(size)
            .filter(|next| *next <= i64::MAX as u64)
            .ok_or_else(|| invalid("Attachment offset overflow"))?;
        let uri = self.encode_key(keys::MEDIA, request.source.unique_key());
        let format = self.encode_key(keys::MEDIA, media_format_key(request)?);
        let data = self.encode_value(data)?;
        let stored_size = data.len() as u64;
        self.write().await?.with_transaction::<_, Error, _>(move |txn| {
            let metadata: Option<(Option<u64>, u64, bool)> = txn.query_row(
                "SELECT expected_size, written_size, complete FROM media_chunked WHERE uri = ? AND format = ?",
                (&uri, &format), |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)),
            ).optional()?;
            let Some((expected, written, complete)) = metadata else {
                return Err(invalid("Attachment staging does not exist"));
            };
            if complete || offset != written || expected.is_some_and(|expected| next > expected) {
                return Err(invalid("Attachment chunks must be contiguous and fit the expected size"));
            }
            txn.execute(
                "INSERT INTO media_chunks(uri, format, offset, size, data) VALUES (?, ?, ?, ?, ?)",
                (&uri, &format, offset, size, data),
            )?;
            txn.execute("UPDATE media_chunked SET written_size = ?, stored_size = stored_size + ? WHERE uri = ? AND format = ?", (next, stored_size, uri, format))?;
            Ok(())
        }).await
    }

    /// Publish a completely staged attachment. If a size was supplied to
    /// `begin_chunked`, it must match exactly. Returns the actual byte length.
    pub async fn finish_chunked(&self, request: &MediaRequestParameters) -> Result<u64> {
        self.require_chunk_encryption()?;
        let uri = self.encode_key(keys::MEDIA, request.source.unique_key());
        let format = self.encode_key(keys::MEDIA, media_format_key(request)?);
        self.write().await?.with_transaction::<_, Error, _>(move |txn| {
            let metadata: Option<(Option<u64>, u64)> = txn.query_row(
                "SELECT expected_size, written_size FROM media_chunked WHERE uri = ? AND format = ?",
                (&uri, &format), |row| Ok((row.get(0)?, row.get(1)?)),
            ).optional()?;
            let Some((expected, written)) = metadata else { return Err(invalid("Attachment staging does not exist")); };
            if expected.is_some_and(|expected| expected != written) {
                return Err(invalid("Attachment staging is incomplete"));
            }
            txn.execute("UPDATE media_chunked SET complete = TRUE WHERE uri = ? AND format = ?", (uri, format))?;
            Ok(written)
        }).await
    }

    /// Transfer a completed staging object to one durable enqueue operation.
    /// Claims are store-wide, so reusing a source in a different room cannot
    /// give two queue entries ownership of the same attachment bytes.
    pub async fn claim_chunked(&self, request: &MediaRequestParameters) -> Result<bool> {
        self.require_chunk_encryption()?;
        let uri = self.encode_key(keys::MEDIA, request.source.unique_key());
        let format = self.encode_key(keys::MEDIA, media_format_key(request)?);
        Ok(self.write().await?.execute(
            "UPDATE media_chunked SET claimed = TRUE WHERE uri = ? AND format = ? AND complete IS TRUE AND claimed IS FALSE",
            (uri, format),
        ).await? == 1)
    }

    /// Remove abandoned protected staging after the SDK has successfully read
    /// all durable queue references. Call only under the account lease before
    /// new uploads or downloads are allowed to begin. Normal remote cache
    /// entries, whose retention protection was released, are left alone.
    pub async fn remove_unreferenced_chunked(
        &self,
        references: &[MediaRequestParameters],
    ) -> Result<()> {
        let keep = references
            .iter()
            .map(|request| {
                Ok((
                    self.encode_key(keys::MEDIA, request.source.unique_key())
                        .as_ref()
                        .to_vec(),
                    self.encode_key(keys::MEDIA, media_format_key(request)?)
                        .as_ref()
                        .to_vec(),
                ))
            })
            .collect::<Result<std::collections::HashSet<(Vec<u8>, Vec<u8>)>>>()?;
        self.write().await?.with_transaction::<_, Error, _>(move |txn| {
            let mut statement = txn.prepare("SELECT c.uri, c.format FROM media_chunked c JOIN media m ON c.uri = m.uri AND c.format = m.format WHERE m.ignore_policy IS TRUE")?;
            let mut rows = statement.query(())?;
            let mut remove = Vec::new();
            while let Some(row) = rows.next()? {
                let key = (row.get::<_, Vec<u8>>(0)?, row.get::<_, Vec<u8>>(1)?);
                if !keep.contains(&key) { remove.push(key); }
            }
            drop(rows);
            drop(statement);
            for (uri, format) in remove {
                txn.execute("DELETE FROM media WHERE uri = ? AND format = ?", (uri, format))?;
            }
            Ok(())
        }).await?;
        self.reclaim_free_pages().await;
        Ok(())
    }

    /// Read a bounded piece of a completed attachment. May return fewer bytes
    /// at a chunk boundary. `Some([])` is EOF; absent or unfinished content
    /// returns `None`. This never materializes the entire attachment.
    pub async fn read_chunked(
        &self,
        request: &MediaRequestParameters,
        offset: u64,
        max_bytes: usize,
    ) -> Result<Option<Vec<u8>>> {
        self.require_chunk_encryption()?;
        if max_bytes == 0 || max_bytes > MAX_CHUNK || offset > i64::MAX as u64 {
            return Err(invalid("Invalid attachment read range"));
        }
        let uri = self.encode_key(keys::MEDIA, request.source.unique_key());
        let format = self.encode_key(keys::MEDIA, media_format_key(request)?);
        let timestamp = time_to_timestamp(SystemTime::now());
        let chunk = self.write().await?.with_transaction::<_, Error, _>(move |txn| {
            // Reading also updates SDK retention metadata, just like ordinary
            // get_media_content. The transaction prevents a concurrent remove
            // or rename from splitting the metadata and chunk lookup.
            txn.execute("UPDATE media SET last_access = ? WHERE uri = ? AND format = ?", (timestamp, &uri, &format))?;
            let size: Option<u64> = txn.query_row(
                "SELECT written_size FROM media_chunked WHERE uri = ? AND format = ? AND complete IS TRUE",
                (&uri, &format), |row| row.get(0),
            ).optional()?;
            let Some(size) = size else { return Ok(None); };
            if offset > size { return Err(invalid("Attachment read is past its end")); }
            if offset == size { return Ok(Some((offset, 0, Vec::<u8>::new()))); }
            let chunk = txn.query_row(
                "SELECT offset, size, data FROM media_chunks WHERE uri = ? AND format = ? AND offset <= ? AND offset + size > ? ORDER BY offset DESC LIMIT 1",
                (&uri, &format, offset, offset), |row| Ok((row.get::<_, u64>(0)?, row.get::<_, usize>(1)?, row.get::<_, Vec<u8>>(2)?)),
            ).optional()?.ok_or_else(|| invalid("Attachment storage is missing a chunk"))?;
            Ok(Some(chunk))
        }).await?;
        let Some((start, size, data)) = chunk else {
            return Ok(None);
        };
        if size == 0 {
            return Ok(Some(Vec::new()));
        }
        let decoded = Zeroizing::new(self.decode_value(&data)?.into_owned());
        if decoded.len() != size {
            return Err(invalid("Attachment chunk size is inconsistent"));
        }
        let start =
            usize::try_from(offset - start).map_err(|_| invalid("Attachment offset is invalid"))?;
        let end = (start + max_bytes).min(decoded.len());
        Ok(Some(decoded[start..end].to_vec()))
    }

    /// Return the size only after the complete staged file was published.
    pub async fn chunked_size(&self, request: &MediaRequestParameters) -> Result<Option<u64>> {
        let uri = self.encode_key(keys::MEDIA, request.source.unique_key());
        let format = self.encode_key(keys::MEDIA, media_format_key(request)?);
        self.read().await?.with_transaction::<_, Error, _>(move |txn| {
            Ok(txn.query_row(
                "SELECT written_size FROM media_chunked WHERE uri = ? AND format = ? AND complete IS TRUE",
                (uri, format), |row| row.get(0),
            ).optional()?)
        }).await
    }

    /// Cancel unfinished staging or release completed content and all chunks,
    /// and give their space back to the file system.
    pub async fn remove_chunked(&self, request: &MediaRequestParameters) -> Result<()> {
        self.remove_media_content(request).await?;
        self.reclaim_free_pages().await;
        Ok(())
    }

    /// Atomically move all chunks with the SDK media key after upload.
    pub async fn replace_chunked_key(
        &self,
        from: &MediaRequestParameters,
        to: &MediaRequestParameters,
    ) -> Result<()> {
        self.replace_media_key(from, to).await
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use matrix_sdk_base::media::MediaFormat;
    use matrix_sdk_test::async_test;
    use ruma::{OwnedMxcUri, events::room::MediaSource};

    fn request(name: &str) -> MediaRequestParameters {
        MediaRequestParameters {
            source: MediaSource::Plain(OwnedMxcUri::from(format!(
                "mxc://send-queue.localhost/{name}"
            ))),
            format: MediaFormat::File,
        }
    }

    async fn store(root: &Path) -> SqliteMediaStore {
        SqliteMediaStore::open(root, Some("synthetic-chunk-store-passphrase"))
            .await
            .unwrap()
    }

    #[async_test]
    async fn test_completed_chunks_are_encrypted_durable_and_read_in_bounded_pieces() {
        let root = tempfile::tempdir().unwrap();
        let store = store(root.path()).await;
        let request = request("complete");
        let first = b"private media bytes never stored in the clear".repeat(4000);
        let second = vec![42; MAX_CHUNK];
        let size = (first.len() + second.len()) as u64;
        store.begin_chunked(&request, Some(size)).await.unwrap();
        store
            .write_chunked(&request, 0, first.clone())
            .await
            .unwrap();
        store
            .write_chunked(&request, first.len() as u64, second.clone())
            .await
            .unwrap();
        assert_eq!(store.chunked_size(&request).await.unwrap(), None);
        assert_eq!(
            store.read_chunked(&request, 0, MAX_CHUNK).await.unwrap(),
            None
        );
        assert_eq!(store.finish_chunked(&request).await.unwrap(), size);
        // The legacy full-buffer API must not mistake the encrypted metadata
        // placeholder for a successfully downloaded empty attachment.
        assert_eq!(store.get_media_content(&request).await.unwrap(), None);
        let encrypted: Vec<u8> = store
            .read()
            .await
            .unwrap()
            .with_transaction::<_, Error, _>(|txn| {
                Ok(txn.query_row(
                    "SELECT data FROM media_chunks ORDER BY offset LIMIT 1",
                    (),
                    |row| row.get(0),
                )?)
            })
            .await
            .unwrap();
        assert!(!encrypted.windows(20).any(|bytes| bytes == &first[..20]));
        store.close().await.unwrap();
        let reopened = self::store(root.path()).await;
        assert_eq!(reopened.chunked_size(&request).await.unwrap(), Some(size));
        let mut content = Vec::new();
        loop {
            let piece = reopened
                .read_chunked(&request, content.len() as u64, 60000)
                .await
                .unwrap()
                .unwrap();
            assert!(piece.len() <= 60000);
            if piece.is_empty() {
                break;
            }
            content.extend(piece);
        }
        assert_eq!(content, [first, second].concat());
    }

    #[async_test]
    async fn test_rejects_out_of_order_oversize_and_incomplete_chunks_without_advancing() {
        let root = tempfile::tempdir().unwrap();
        let store = store(root.path()).await;
        let request = request("ordered");
        store.begin_chunked(&request, Some(6)).await.unwrap();
        assert!(store.write_chunked(&request, 1, vec![1]).await.is_err());
        assert!(
            store
                .write_chunked(&request, 0, vec![1; MAX_CHUNK + 1])
                .await
                .is_err()
        );
        store
            .write_chunked(&request, 0, vec![1, 2, 3])
            .await
            .unwrap();
        assert!(store.write_chunked(&request, 0, vec![1]).await.is_err());
        assert!(store.finish_chunked(&request).await.is_err());
        assert!(store.write_chunked(&request, 3, vec![4; 4]).await.is_err());
        store
            .write_chunked(&request, 3, vec![4, 5, 6])
            .await
            .unwrap();
        assert_eq!(store.finish_chunked(&request).await.unwrap(), 6);
        assert!(store.write_chunked(&request, 6, vec![7]).await.is_err());
        assert_eq!(
            store.read_chunked(&request, 2, 3).await.unwrap(),
            Some(vec![3])
        );
        assert_eq!(
            store.read_chunked(&request, 3, 3).await.unwrap(),
            Some(vec![4, 5, 6])
        );
        assert!(store.read_chunked(&request, 7, 1).await.is_err());
    }

    #[async_test]
    async fn test_abandoned_staging_is_removed_but_completed_unknown_size_survives() {
        let root = tempfile::tempdir().unwrap();
        let store = store(root.path()).await;
        let abandoned = request("abandoned");
        let complete = request("durable");
        for request in [&abandoned, &complete] {
            store.begin_chunked(request, None).await.unwrap();
            store.write_chunked(request, 0, vec![9; 12]).await.unwrap();
        }
        assert_eq!(store.finish_chunked(&complete).await.unwrap(), 12);
        store.close().await.unwrap();
        let reopened = self::store(root.path()).await;
        assert!(reopened.finish_chunked(&abandoned).await.is_err());
        assert_eq!(reopened.chunked_size(&complete).await.unwrap(), Some(12));
        reopened.remove_chunked(&complete).await.unwrap();
        let count: usize = reopened
            .read()
            .await
            .unwrap()
            .with_transaction::<_, Error, _>(|txn| {
                Ok(txn.query_row("SELECT count(*) FROM media_chunks", (), |row| row.get(0))?)
            })
            .await
            .unwrap();
        assert_eq!(count, 0);
    }

    #[async_test]
    async fn test_upload_key_replacement_and_uri_removal_cascade_to_chunks() {
        let root = tempfile::tempdir().unwrap();
        let store = store(root.path()).await;
        let local = request("rename");
        let remote = MediaRequestParameters {
            source: MediaSource::Plain(OwnedMxcUri::from("mxc://example.test/uploaded")),
            format: MediaFormat::File,
        };
        store.begin_chunked(&local, Some(3)).await.unwrap();
        store.write_chunked(&local, 0, vec![1, 2, 3]).await.unwrap();
        store.finish_chunked(&local).await.unwrap();
        store
            .set_ignore_media_retention_policy(&local, IgnoreMediaRetentionPolicy::No)
            .await
            .unwrap();
        store.replace_media_key(&local, &remote).await.unwrap();
        assert_eq!(store.chunked_size(&local).await.unwrap(), None);
        assert_eq!(
            store.read_chunked(&remote, 0, 3).await.unwrap(),
            Some(vec![1, 2, 3])
        );
        store
            .remove_media_content_for_uri(remote.uri())
            .await
            .unwrap();
        assert_eq!(store.chunked_size(&remote).await.unwrap(), None);
    }

    #[async_test]
    async fn test_chunk_staging_never_falls_back_to_plaintext() {
        let root = tempfile::tempdir().unwrap();
        let store = SqliteMediaStore::open(root.path(), None).await.unwrap();
        assert!(
            store
                .begin_chunked(&request("unencrypted"), Some(1))
                .await
                .is_err()
        );
    }

    #[async_test]
    async fn test_claims_are_atomic_and_startup_collection_keeps_only_durable_owners() {
        let root = tempfile::tempdir().unwrap();
        let store = store(root.path()).await;
        let kept = request("queued");
        let orphan = request("claimed-before-crash");
        let download = request("temporary-download");
        let cached = request("released-cache");
        for request in [&kept, &orphan, &download, &cached] {
            store.begin_chunked(request, Some(1)).await.unwrap();
            assert!(!store.claim_chunked(request).await.unwrap());
            store.write_chunked(request, 0, vec![42]).await.unwrap();
            store.finish_chunked(request).await.unwrap();
        }
        let (first, second) = tokio::join!(store.claim_chunked(&kept), store.claim_chunked(&kept));
        assert_ne!(first.unwrap(), second.unwrap());
        assert!(store.claim_chunked(&orphan).await.unwrap());
        store
            .set_ignore_media_retention_policy(&cached, IgnoreMediaRetentionPolicy::No)
            .await
            .unwrap();
        store
            .remove_unreferenced_chunked(std::slice::from_ref(&kept))
            .await
            .unwrap();
        assert_eq!(store.chunked_size(&kept).await.unwrap(), Some(1));
        assert_eq!(store.chunked_size(&cached).await.unwrap(), Some(1));
        assert_eq!(store.chunked_size(&orphan).await.unwrap(), None);
        assert_eq!(store.chunked_size(&download).await.unwrap(), None);
    }

    #[async_test]
    async fn test_retention_counts_chunk_bytes_and_respects_queue_protection() {
        let root = tempfile::tempdir().unwrap();
        let store = store(root.path()).await;
        let queued = request("queued");
        let cache = request("cache");
        for request in [&queued, &cache] {
            store.begin_chunked(request, Some(1000)).await.unwrap();
            store
                .write_chunked(request, 0, vec![42; 1000])
                .await
                .unwrap();
            store.finish_chunked(request).await.unwrap();
        }
        store
            .set_ignore_media_retention_policy(&cache, IgnoreMediaRetentionPolicy::No)
            .await
            .unwrap();
        let mut policy = MediaRetentionPolicy::default();
        policy.max_file_size = Some(500);
        store.clean_inner(policy, SystemTime::now()).await.unwrap();
        assert_eq!(store.chunked_size(&queued).await.unwrap(), Some(1000));
        assert_eq!(store.chunked_size(&cache).await.unwrap(), None);
    }

    async fn stage(store: &SqliteMediaStore, request: &MediaRequestParameters, chunks: usize) {
        let size = (chunks * MAX_CHUNK) as u64;
        store.begin_chunked(request, Some(size)).await.unwrap();
        for index in 0..chunks {
            store
                .write_chunked(request, (index * MAX_CHUNK) as u64, vec![7; MAX_CHUNK])
                .await
                .unwrap();
        }
    }

    async fn size(store: &SqliteMediaStore) -> usize {
        store.get_db_size().await.unwrap().unwrap()
    }

    /// 0 for none, 2 for incremental.
    async fn auto_vacuum(store: &SqliteMediaStore) -> u8 {
        store
            .write()
            .await
            .unwrap()
            .query_row("PRAGMA auto_vacuum", (), |row| row.get(0))
            .await
            .unwrap()
    }

    #[async_test]
    async fn test_removed_staging_gives_its_space_back() {
        let root = tempfile::tempdir().unwrap();
        let store = store(root.path()).await;
        // A new store uses incremental auto-vacuum from its first table.
        assert_eq!(auto_vacuum(&store).await, 2);
        let baseline = size(&store).await;
        // A released Save or a cancelled upload.
        let released = request("released");
        stage(&store, &released, 32).await;
        store.finish_chunked(&released).await.unwrap();
        assert!(size(&store).await > baseline + 32 * MAX_CHUNK);
        store.remove_chunked(&released).await.unwrap();
        assert!(size(&store).await < baseline + MAX_CHUNK);
        // Completed staging that no queued send refers to any more.
        let orphaned = request("orphaned");
        stage(&store, &orphaned, 32).await;
        store.finish_chunked(&orphaned).await.unwrap();
        store.remove_unreferenced_chunked(&[]).await.unwrap();
        assert_eq!(store.chunked_size(&orphaned).await.unwrap(), None);
        assert!(size(&store).await < baseline + MAX_CHUNK);
        // Unfinished staging that an earlier process left, removed on open.
        stage(&store, &request("abandoned"), 32).await;
        store.close().await.unwrap();
        let reopened = self::store(root.path()).await;
        assert!(size(&reopened).await < baseline + MAX_CHUNK);
    }

    #[async_test]
    async fn test_staging_released_before_live_media_shrinks_the_file_and_the_wal() {
        let root = tempfile::tempdir().unwrap();
        let store = store(root.path()).await;
        // A long Save staged first, then media written while it ran, whose
        // pages now sit after the Save's.
        let released = request("released");
        stage(&store, &released, 32).await;
        store.finish_chunked(&released).await.unwrap();
        let live = request("live");
        stage(&store, &live, 32).await;
        store.finish_chunked(&live).await.unwrap();
        let full = size(&store).await;
        store.remove_chunked(&released).await.unwrap();
        // The live pages move down into the freed space and the file shrinks.
        assert!(size(&store).await + 28 * MAX_CHUNK < full);
        assert_eq!(
            store.read_chunked(&live, (31 * MAX_CHUNK) as u64, MAX_CHUNK).await.unwrap(),
            Some(vec![7; MAX_CHUNK])
        );
        // The write-ahead log does not keep the size of the pages it moved.
        let wal = std::fs::metadata(root.path().join(format!("{DATABASE_NAME}-wal")))
            .map(|metadata| metadata.len())
            .unwrap_or(0);
        assert!(wal < MAX_CHUNK as u64, "the WAL keeps {wal} bytes");
    }

    #[async_test]
    async fn test_a_reclaim_that_frees_nothing_leaves_the_wal_alone() {
        let root = tempfile::tempdir().unwrap();
        let store = store(root.path()).await;
        let cached = request("cached");
        store
            .add_media_content(&cached, vec![1; 1000], IgnoreMediaRetentionPolicy::No)
            .await
            .unwrap();
        let free: u64 = store
            .write()
            .await
            .unwrap()
            .query_row("PRAGMA freelist_count", (), |row| row.get(0))
            .await
            .unwrap();
        assert_eq!(free, 0);
        let wal = || {
            std::fs::metadata(root.path().join(format!("{DATABASE_NAME}-wal")))
                .map(|metadata| metadata.len())
                .unwrap_or(0)
        };
        let before = wal();
        assert!(before > 0);
        // No checkpoint, which would sync and wait for readers for nothing.
        store.reclaim_free_pages().await;
        assert_eq!(wal(), before);
    }

    #[async_test]
    async fn test_an_earlier_store_switches_at_its_next_vacuum_not_at_open() {
        for optimize in [false, true] {
            let root = tempfile::tempdir().unwrap();
            let store = store(root.path()).await;
            // A version 3 store without auto-vacuum, as earlier builds made it.
            let write = store.write().await.unwrap();
            write
                .execute_batch("PRAGMA auto_vacuum = NONE; VACUUM;")
                .await
                .unwrap();
            write
                .with_transaction::<_, Error, _>(|txn| Ok(txn.set_db_version(3)?))
                .await
                .unwrap();
            drop(write);
            store.close().await.unwrap();
            // Opening it does not rewrite the whole database.
            let reopened = self::store(root.path()).await;
            assert_eq!(auto_vacuum(&reopened).await, 0, "optimize: {optimize}");
            // The next VACUUM that the store runs anyway switches it: a
            // cleanup that removed something, or an explicit optimization.
            if optimize {
                reopened.optimize().await.unwrap();
            } else {
                let cached = request("cached");
                reopened
                    .add_media_content(&cached, vec![1; 1000], IgnoreMediaRetentionPolicy::No)
                    .await
                    .unwrap();
                let mut policy = MediaRetentionPolicy::default();
                policy.max_file_size = Some(500);
                reopened.clean_inner(policy, SystemTime::now()).await.unwrap();
                assert_eq!(reopened.get_media_content(&cached).await.unwrap(), None);
            }
            assert_eq!(auto_vacuum(&reopened).await, 2, "optimize: {optimize}");
            let baseline = size(&reopened).await;
            let released = request("released");
            stage(&reopened, &released, 32).await;
            reopened.remove_chunked(&released).await.unwrap();
            assert!(size(&reopened).await < baseline + MAX_CHUNK, "optimize: {optimize}");
        }
    }
}
