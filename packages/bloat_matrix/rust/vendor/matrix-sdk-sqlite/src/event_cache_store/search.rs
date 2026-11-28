//! Durable local search. SQLite transactions record opaque dirty keys; an
//! authenticated encrypted Tantivy index acknowledges them only after commit.
//! Thus interrupted indexing resumes, including events stored only in threads
//! and decryption updates which never reach an in-memory timeline.

use super::{Encryption, SqliteEventCacheStore, can_be_read_back, keys, readable_copy};
use crate::{
    error::{Error, Result},
    utils::SqliteAsyncConnExt,
};
use matrix_sdk_base::deserialized_responses::TimelineEvent;
use matrix_sdk_search::EncryptedMmapDirectory;
use ruma::{OwnedEventId, OwnedRoomId};
use rusqlite::{OptionalExtension, params};
use serde::{Deserialize, Serialize};
use std::{
    collections::{HashMap, HashSet, VecDeque},
    ops::Bound,
    path::Path,
    sync::{Arc, Mutex, Weak},
};
use tantivy::{
    Directory, Index, IndexReader, IndexWriter, Searcher, SegmentReader, TantivyDocument, Term,
    collector::TopDocs,
    query::{AllQuery, BooleanQuery, Occur, Query, RangeQuery, TermQuery, TermSetQuery},
    schema::{
        FAST, Field, INDEXED, IndexRecordOption, STORED, STRING, Schema, TextFieldIndexing,
        TextOptions, Value,
    },
    tokenizer::NgramTokenizer,
};
use zeroize::Zeroizing;

#[path = "search_merge_policy.rs"]
mod merge_policy;
#[path = "search_projection.rs"]
mod projection;
pub use projection::current_body_and_source;

/// Hydrate only unsigned replacement metadata. Preserve the original event's
/// identity, timestamp and encryption provenance; the SDK timeline still owns
/// applying the replacement and deciding its visible message type.
pub(super) fn hydrate_current_edit(
    conn: &rusqlite::Connection,
    encryption: &Encryption,
    room: &ruma::RoomId,
    original: &TimelineEvent,
) -> Result<TimelineEvent> {
    use matrix_sdk_base::deserialized_responses::{
        TimelineEventKind, UnsignedDecryptionResult, UnsignedEventLocation,
    };
    let Some(state) = stored_projection(conn, encryption, room, original)? else {
        return Ok(original.clone());
    };
    let source = state.into_source();
    let replacement = (source.event_id() != original.event_id()).then_some(source);
    let mut raw: serde_json::Value = serde_json::from_str(original.raw().json().get())?;
    if let Some(relations) = raw
        .get_mut("unsigned")
        .and_then(|value| value.get_mut("m.relations"))
        .and_then(serde_json::Value::as_object_mut)
    {
        relations.remove("m.replace");
    }
    if let Some(replacement) = &replacement
        && let Some(object) = raw.as_object_mut()
    {
        let unsigned = object
            .entry("unsigned")
            .or_insert_with(|| serde_json::json!({}));
        if !unsigned.is_object() {
            *unsigned = serde_json::json!({});
        }
        let relations = unsigned
            .as_object_mut()
            .expect("object above")
            .entry("m.relations")
            .or_insert_with(|| serde_json::json!({}));
        if !relations.is_object() {
            *relations = serde_json::json!({});
        }
        relations["m.replace"] = serde_json::from_str(replacement.raw().json().get())?;
    }
    let mut hydrated = original.clone();
    hydrated.replace_raw(ruma::serde::Raw::new(&raw)?.cast_unchecked());
    if let TimelineEventKind::Decrypted(decrypted) = &mut hydrated.kind {
        let map = decrypted
            .unsigned_encryption_info
            .get_or_insert_with(Default::default);
        map.remove(&UnsignedEventLocation::RelationsReplace);
        if let Some(info) = replacement
            .as_ref()
            .and_then(|replacement| replacement.encryption_info())
        {
            map.insert(
                UnsignedEventLocation::RelationsReplace,
                UnsignedDecryptionResult::Decrypted(info.clone()),
            );
        }
    }
    Ok(hydrated)
}

fn stored_projection(
    conn: &rusqlite::Connection,
    encryption: &Encryption,
    room: &ruma::RoomId,
    original: &TimelineEvent,
) -> Result<Option<projection::MessageProjection>> {
    let Some(id) = original.event_id() else {
        return Ok(None);
    };
    let room_key = encryption.encode_room_id(keys::EVENTS, room);
    let event_key = encryption.encode_event_id(keys::EVENTS, id);
    let direct_bundle = if let Some(id) = projection::bundled_edit_id(original) {
        conn.query_row(
            "SELECT content FROM events WHERE room_id=? AND event_id=?",
            params![room_key, encryption.encode_event_id(keys::EVENTS, &id)],
            |row| row.get::<_, Vec<u8>>(0),
        )
        .optional()?
        .map(|bytes| encryption.decode_event(&bytes))
        .transpose()?
    } else {
        None
    };
    let Some(mut state) =
        projection::MessageProjection::new(original, room, direct_bundle.as_ref())
    else {
        return Ok(None);
    };
    let mut related = conn.prepare_cached(
        "SELECT content FROM events WHERE room_id=? AND relates_to=? AND rel_type='m.replace'",
    )?;
    for row in related.query_map(params![room_key, event_key], |row| row.get::<_, Vec<u8>>(0))? {
        state.apply(&encryption.decode_event(&row?)?);
    }
    Ok(Some(state))
}

const BATCH: usize = 1024;
// Room IDs in the event store are keyed hashes. A handle cannot decode events
// for a room the SDK did not know when it created the handle. Leave those
// dirty keys intact for a later handle, without blocking this catch-up. A
// temporary opaque-key table also avoids SQLite's bind-parameter room limit.
fn prepare_known_rooms(
    conn: &rusqlite::Connection,
    rooms: &HashMap<Vec<u8>, OwnedRoomId>,
) -> Result<()> {
    conn.execute_batch("CREATE TEMP TABLE IF NOT EXISTS local_search_known_rooms(room_id BLOB PRIMARY KEY) WITHOUT ROWID; DELETE FROM local_search_known_rooms;")?;
    let mut insert =
        conn.prepare_cached("INSERT INTO local_search_known_rooms(room_id) VALUES (?)")?;
    for key in rooms.keys() {
        insert.execute([key])?;
    }
    Ok(())
}
fn index_error(error: impl std::fmt::Display) -> Error {
    Error::LocalSearch(error.to_string())
}

fn damaged_index(error: &tantivy::TantivyError) -> bool {
    use tantivy::{
        TantivyError,
        directory::error::{OpenDirectoryError, OpenReadError},
    };
    match error {
        TantivyError::DataCorruption(_) => true,
        TantivyError::OpenReadError(OpenReadError::IoError { io_error, .. })
        | TantivyError::OpenDirectoryError(OpenDirectoryError::IoError { io_error, .. })
        | TantivyError::IoError(io_error) => matches!(
            io_error.kind(),
            std::io::ErrorKind::InvalidData | std::io::ErrorKind::UnexpectedEof
        ),
        _ => false,
    }
}

// Whether a rename failed because something inside the directory is still
// open. Windows refuses to rename a directory while any file in it is open.
#[cfg(windows)]
fn directory_in_use(error: &std::io::Error) -> bool {
    // ERROR_ACCESS_DENIED and ERROR_SHARING_VIOLATION.
    matches!(error.raw_os_error(), Some(5 | 32))
}

/// Detaches an index directory and removes it. Returns false, leaving the
/// directory for a later attempt, while another writer still uses it.
fn retire_index(path: &Path) -> Result<bool> {
    // Legacy releases and other readers may still own their writer. Never
    // remove a live index or follow a link out of the account directory.
    if !std::fs::symlink_metadata(path)
        .map_err(index_error)?
        .is_dir()
    {
        return Err(index_error("Expected a local search index directory"));
    }
    let directory = tantivy::directory::MmapDirectory::open(path).map_err(index_error)?;
    let writer = match directory.acquire_lock(&tantivy::directory::INDEX_WRITER_LOCK) {
        Ok(writer) => writer,
        // An older owner can finish indexing with its own durable outbox.
        Err(tantivy::directory::error::LockError::LockBusy) => return Ok(false),
        Err(error) => return Err(index_error(error)),
    };
    let stamp = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_err(index_error)?
        .as_nanos();
    let retired = path.with_extension(format!("damaged-{stamp}"));
    // Elsewhere the writer lock is held across the rename so that no other
    // writer can start in between. Windows refuses to rename a directory
    // while a file inside it, including this lock, is open: release it first.
    // A writer that opens the index in the meantime keeps its files open,
    // which makes the rename fail, so the index is then left for later.
    #[cfg(windows)]
    {
        drop(writer);
        drop(directory);
        match std::fs::rename(path, &retired) {
            Ok(()) => {}
            Err(error) if directory_in_use(&error) => {
                // ERROR_ACCESS_DENIED also covers a permission that never
                // allows the rename; record the code so such a copy can be
                // told apart from one that is only open for now.
                tracing::warn!(
                    code = error.raw_os_error(),
                    "Could not rename a local search index directory; leaving it for a later attempt"
                );
                return Ok(false);
            }
            Err(error) => return Err(index_error(error)),
        }
    }
    #[cfg(not(windows))]
    {
        std::fs::rename(path, &retired).map_err(index_error)?;
        drop(writer);
        drop(directory);
    }
    // The index is detached now. A removal that fails here is retried by
    // cleanup_obsolete_indexes, which also removes leftover damaged copies.
    if let Err(error) = std::fs::remove_dir_all(&retired) {
        tracing::warn!(kind = ?error.kind(), "Could not remove a retired local search index yet");
    }
    Ok(true)
}

/// Retires the damaged current index. Search keeps failing with the original
/// error while another writer still holds it, so record why it stays.
fn retire_damaged_index(path: &Path) -> Result<()> {
    if !retire_index(path)? {
        tracing::warn!("A damaged local search index is still in use; it will be rebuilt later");
    }
    Ok(())
}

// Best effort: an obsolete or damaged copy that cannot be removed now is
// retried on the next open and never prevents the current index from opening.
fn cleanup_obsolete_indexes(account: &Path) -> Result<()> {
    for entry in std::fs::read_dir(account).map_err(index_error)? {
        let entry = entry.map_err(index_error)?;
        let name = entry.file_name();
        let Some(name) = name.to_str() else { continue };
        let obsolete = matches!(name, "local-message-search-v3" | "local-message-search-v4");
        let damaged = name
            .split_once(".damaged-")
            .is_some_and(|(prefix, suffix)| {
                matches!(
                    prefix,
                    "local-message-search-v3"
                        | "local-message-search-v4"
                        | "local-message-search-v5"
                ) && !suffix.is_empty()
                    && suffix.bytes().all(|b| b.is_ascii_digit())
            });
        if (obsolete || damaged) && entry.file_type().map_err(index_error)?.is_dir() {
            match retire_index(&entry.path()) {
                Ok(true) => {}
                Ok(false) => tracing::info!(
                    index = name,
                    "An obsolete local search index is still in use; retiring it later"
                ),
                Err(error) => {
                    tracing::warn!(?error, "Could not retire an obsolete local search index");
                }
            }
        }
    }
    Ok(())
}

fn prune_legacy_tombstones(txn: &rusqlite::Transaction<'_>, database: &Path) -> Result<()> {
    // An old writer reads its event batch only after opening its index. A
    // future fresh index will backfill existing events, which excludes these
    // deletions. Keep live keys: a concurrently opening legacy reader may
    // already have enqueued them before creating its directory.
    for name in ["local-message-search-v3", "local-message-search-v4"] {
        if database
            .with_file_name(name)
            .try_exists()
            .map_err(index_error)?
        {
            return Ok(());
        }
    }
    txn.execute(
        "DELETE FROM local_search_outbox WHERE event_id IN
         (SELECT event_id FROM local_search_legacy_tombstones)",
        [],
    )?;
    Ok(())
}

/// Counts for resumable preparation, not an artificial history limit.
#[derive(Clone, Debug)]
pub struct IndexProgress {
    /// Effective text messages in the durable index.
    pub indexed_events: u64,
    /// Stored changes still awaiting indexing.
    pub pending_events: u64,
}

/// An effective message with its current SDK decryption/authenticity metadata.
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct LocalSearchMessage {
    /// Stable tie-breaker within this immutable snapshot.
    pub order_key: u64,
    /// Owning Matrix room.
    pub room_id: OwnedRoomId,
    /// Original event (and thread metadata).
    pub event: TimelineEvent,
    /// Valid replacement supplying the body, or the original event.
    pub source: TimelineEvent,
    /// Current searchable text.
    pub body: String,
}

impl LocalSearchMessage {
    /// The relation on the original message, independent of edits to its text.
    pub fn thread_root(&self) -> Option<OwnedEventId> {
        #[derive(Deserialize)]
        struct Content {
            #[serde(rename = "m.relates_to")]
            relation: Option<Relation>,
        }
        #[derive(Deserialize)]
        struct Relation { rel_type: String, event_id: OwnedEventId }
        let relation = self.event.raw().get_field::<Content>("content").ok()??.relation?;
        (relation.rel_type == "m.thread" && self.event.event_id() != Some(relation.event_id.as_ref())).then_some(relation.event_id)
    }
}

/// Chronological page direction.
#[derive(Clone, Copy, Debug)]
pub enum SearchOrder {
    /// Most recent first.
    Newest,
    /// Oldest first, for exports.
    Oldest,
}

/// A bounded page; the snapshot retains the continuation.
pub struct LocalSearchPage {
    /// Messages in stable chronological order.
    pub messages: Vec<LocalSearchMessage>,
    /// Whether another page may contain messages.
    pub has_more: bool,
}

#[derive(Clone)]
struct Fields {
    key: Field,
    room: Field,
    thread: Field,
    sender: Field,
    grams: Field,
    date: Field,
    sequence: Field,
    message: Field,
}
impl Fields {
    fn schema() -> (Schema, Self) {
        let mut builder = Schema::builder();
        let key = builder.add_bytes_field("key", INDEXED);
        let room = builder.add_text_field("room", STRING);
        let thread = builder.add_text_field("thread", STRING);
        let sender = builder.add_text_field("sender", STRING);
        let grams = builder.add_text_field(
            "grams",
            TextOptions::default().set_indexing_options(
                TextFieldIndexing::default()
                    .set_tokenizer("substring")
                    .set_index_option(IndexRecordOption::Basic),
            ),
        );
        let date = builder.add_u64_field("date", FAST | INDEXED);
        let sequence = builder.add_u64_field("sequence", FAST | INDEXED);
        let message = builder.add_bytes_field("message", STORED);
        (
            builder.build(),
            Self {
                key,
                room,
                thread,
                sender,
                grams,
                date,
                sequence,
                message,
            },
        )
    }
}

type SnapshotReader = Mutex<Option<Searcher>>;

#[derive(Default)]
pub(super) struct SearchState {
    pub(super) writer: Option<SearchWriter>,
    pub(super) closed: bool,
    pub(super) snapshots: Vec<Weak<SnapshotReader>>,
}

pub(super) struct SearchWriter {
    writer: IndexWriter,
    reader: IndexReader,
    fields: Fields,
}

impl SearchWriter {
    pub(super) fn finish(self) {
        drop(self.reader);
        if let Err(error) = self.writer.wait_merging_threads() {
            tracing::warn!(?error, "Error finishing local search merges");
        }
    }
}

/// Handle to the event store's encrypted search index. Clones share its writer.
#[derive(Clone)]
pub struct LocalSearchIndex {
    store: SqliteEventCacheStore,
    rooms: Arc<HashMap<Vec<u8>, OwnedRoomId>>,
    excluded_senders: Vec<String>,
}

impl SqliteEventCacheStore {
    /// Build a search handle using the rooms known by the SDK state store.
    pub fn local_search_index(&self, rooms: Vec<OwnedRoomId>) -> LocalSearchIndex {
        let rooms = rooms
            .into_iter()
            .map(|id| {
                (
                    self.encryption.encode_room_id(keys::EVENTS, &id).to_vec(),
                    id,
                )
            })
            .collect();
        LocalSearchIndex {
            store: self.clone(),
            rooms: Arc::new(rooms),
            excluded_senders: Vec::new(),
        }
    }
}

impl LocalSearchIndex {
    /// Coalesced wake-up for the single maintenance owner after event writes commit.
    /// The durable outbox remains authoritative across cancellation and restarts.
    pub fn change_notifier(&self) -> Arc<tokio::sync::Notify> {
        self.store.search_changes.clone()
    }

    /// Revision of replacements/deletions; appending ordinary new events
    /// does not invalidate an existing snapshot's stable pages.
    pub async fn change_revision(&self) -> Result<u64> {
        self.store
            .read()
            .await?
            .interact(|conn| {
                conn.query_row("SELECT revision FROM local_search_revision", [], |row| {
                    row.get(0)
                })
            })
            .await
            .map_err(index_error)?
            .map_err(Into::into)
    }
    /// Apply the SDK's current ignore policy when presenting retained history.
    pub fn excluding_senders(mut self, senders: Vec<String>) -> Self {
        self.excluded_senders = senders;
        self
    }
    /// Apply one bounded durable batch. Cancellation cannot lose an update:
    /// acknowledgement follows the encrypted index commit and checks sequence.
    pub async fn catch_up_batch(&self) -> Result<IndexProgress> {
        let mut guard = self.store.search.clone().lock_owned().await;
        if guard.closed {
            return Err(Error::StoreClosed);
        }
        if guard.writer.is_none() {
            let path = self.store.db_path.with_file_name("local-message-search-v5");
            let password = self
                .store
                .encryption
                .cipher
                .as_ref()
                .map(|cipher| {
                    Zeroizing::new(
                        cipher
                            .hash_key("local-message-search-v5", b"directory-password")
                            .iter()
                            .map(|byte| format!("{byte:02x}"))
                            .collect::<String>(),
                    )
                })
                .ok_or_else(|| index_error("Search requires an encrypted SDK event store"))?;
            let parent = self.store.db_path.clone();
            let fresh = tokio::task::spawn_blocking(move || -> Result<bool> {
                let account = parent
                    .parent()
                    .ok_or_else(|| index_error("Missing account directory"))?;
                cleanup_obsolete_indexes(account)?;
                account
                    .join("local-message-search-v5/meta.json")
                    .try_exists()
                    .map(|exists| !exists)
                    .map_err(index_error)
            })
            .await
            .map_err(index_error)??;
            // Missing derived data is recoverable from SDK-owned event content.
            // Never acknowledge the existing outbox before rebuilding it.
            let database = self.store.db_path.clone();
            self.store.write().await?.with_transaction(move |txn| -> Result<()> {
                prune_legacy_tombstones(txn, &database)?;
                if fresh {
                    txn.execute("INSERT OR IGNORE INTO local_search_outbox_v5(event_id,room_id) SELECT event_id,room_id FROM events", [])?;
                }
                Ok(())
            }).await?;
            guard = tokio::task::spawn_blocking(move || -> Result<_> {
                std::fs::create_dir_all(&path).map_err(index_error)?;
                // The input is a 256-bit derived key, not a user password.
                let (schema, fields) = Fields::schema();
                let opened = EncryptedMmapDirectory::open_or_create(&path, &password, 1)
                    .map_err(tantivy::TantivyError::from)
                    .and_then(|directory| Index::open_or_create(directory, schema));
                let index = match opened {
                    Ok(index) => index,
                    Err(error) => {
                        if damaged_index(&error) {
                            // Detach the derived index atomically. An interruption must not
                            // leave half an old index looking like a reusable current index.
                            retire_damaged_index(&path)?;
                        }
                        return Err(index_error(error));
                    }
                };
                // Segment files are read when the writer and reader open. A
                // damaged segment is retired like damaged metadata, so the
                // next attempt rebuilds from the SDK's retained events.
                let parts = (|| -> tantivy::Result<_> {
                    index
                        .tokenizers()
                        .register("substring", NgramTokenizer::new(2, 3, false)?);
                    let writer = index.writer_with_num_threads(1, 32_000_000)?;
                    writer.set_merge_policy(Box::new(merge_policy::BoundedMergePolicy::new(
                        path.clone(),
                    )));
                    let reader = index.reader()?;
                    Ok((writer, reader))
                })();
                let (writer, reader) = match parts {
                    Ok(parts) => parts,
                    Err(error) => {
                        // The failed writer released its lock when it was
                        // dropped; release the index before retiring it.
                        drop(index);
                        if damaged_index(&error) {
                            retire_damaged_index(&path)?;
                        }
                        return Err(index_error(error));
                    }
                };
                guard.writer = Some(SearchWriter {
                    writer,
                    reader,
                    fields,
                });
                Ok(guard)
            })
            .await
            .map_err(index_error)??;
        }
        let encryption = self.store.encryption.clone();
        let rooms = self.rooms.clone();
        let (batch,digest_upgrades) = self.store.read().await?.interact(move |conn| -> Result<_> {
            prepare_known_rooms(conn, &rooms)?;
            let mut pending = conn.prepare("SELECT o.sequence,o.event_id,o.room_id,e.content,e.search_digest FROM local_search_outbox_v5 o LEFT JOIN events e ON e.event_id=o.event_id LEFT JOIN local_search_known_rooms k ON k.room_id=o.room_id WHERE e.event_id IS NULL OR (e.room_id=o.room_id AND k.room_id IS NOT NULL) ORDER BY o.sequence LIMIT ?")?;
            let rows = pending.query_map([BATCH], |row| Ok((row.get::<_,u64>(0)?,row.get::<_,Vec<u8>>(1)?,row.get::<_,Vec<u8>>(2)?,row.get::<_,Option<Vec<u8>>>(3)?,row.get::<_,Option<Vec<u8>>>(4)?)))?.collect::<rusqlite::Result<Vec<_>>>()?;
            let mut result = Vec::with_capacity(rows.len());
            let mut upgrades = Vec::new();
            for (sequence,key,room,content,digest) in rows {
                let message = if let (Some(room_id),Some(content)) = (rooms.get(&room),content) {
                    let original = encryption.decode_event(&content)?;
                    // Old stores can contain a raw event whose content is too large for
                    // the structured search document. Keep the source and index its readable copy.
                    let original = if can_be_read_back(&serde_json::to_vec(&original)?) {
                        original
                    } else {
                        readable_copy(&original)?
                    };
                    if digest.is_none() {upgrades.push((key.clone(),content.clone(),encryption.search_digest(&original)?));}
stored_projection(conn,&encryption,room_id,&original)?.and_then(|state|state.finish())
    .map(|(body,source)| LocalSearchMessage {order_key:sequence,room_id:room_id.clone(),event:original,source,body})
                } else { None };
                result.push((sequence,key,message));
            }
            Ok((result,upgrades))
        }).await.map_err(index_error)??;
        // A search against an up-to-date index must not create another commit
        // or re-open every segment just to acknowledge an empty outbox.
        if batch.is_empty() {
            return Ok(IndexProgress {
                indexed_events: guard
                    .writer
                    .as_ref()
                    .expect("initialized above")
                    .reader
                    .searcher()
                    .num_docs(),
                pending_events: 0,
            });
        }
        let ack: Vec<_> = batch
            .iter()
            .map(|(sequence, key, _)| (*sequence, key.clone()))
            .collect();
        let (returned, indexed) = tokio::task::spawn_blocking(move || -> Result<_> {
            let index = guard.writer.as_mut().expect("initialized above");
            for (sequence, key, message) in batch {
                index
                    .writer
                    .delete_term(Term::from_field_bytes(index.fields.key, &key));
                if let Some(message) = message {
                    let mut doc = TantivyDocument::default();
                    doc.add_bytes(index.fields.key, &key);
                    doc.add_text(index.fields.room, message.room_id.as_str());
                    // Every event can become a thread root, including after this commit.
                    if let Some(id) = message.event.event_id() { doc.add_text(index.fields.thread, id.as_str()); }
                    if let Some(root) = message.thread_root() { doc.add_text(index.fields.thread, root.as_str()); }
                    if let Some(sender) = message.event.sender() {
                        doc.add_text(index.fields.sender, sender.as_str());
                    }
                    doc.add_text(index.fields.grams, message.body.to_lowercase());
                    doc.add_u64(
                        index.fields.date,
                        message
                            .event
                            .timestamp()
                            .map(|t| u64::from(t.0))
                            .unwrap_or(0),
                    );
                    doc.add_u64(index.fields.sequence, sequence);
                    doc.add_bytes(index.fields.message, &serde_json::to_vec(&message)?);
                    index.writer.add_document(doc).map_err(index_error)?;
                }
            }
            index.writer.commit().map_err(index_error)?;
            index.reader.reload().map_err(index_error)?;
            let count = index.reader.searcher().num_docs();
            Ok((guard, count))
        })
        .await
        .map_err(index_error)??;
        guard = returned;
        let rooms = self.rooms.clone();
        let database = self.store.db_path.clone();
        let pending = self.store.write().await?.with_transaction(move |txn| -> Result<u64> {
            prune_legacy_tombstones(txn, &database)?;
            prepare_known_rooms(txn, &rooms)?;
            let mut upgrade=txn.prepare("UPDATE events SET search_digest=? WHERE event_id=? AND content=? AND search_digest IS NULL")?;
            for (key,content,digest) in digest_upgrades {upgrade.execute(params![digest,key,content])?;}
            let mut remove = txn.prepare("DELETE FROM local_search_outbox_v5 WHERE event_id=? AND sequence=?")?;
            for (sequence,key) in ack { remove.execute(params![key,sequence])?; }
            Ok(txn.query_row("SELECT COUNT(*) FROM local_search_outbox_v5 o LEFT JOIN events e ON e.event_id=o.event_id LEFT JOIN local_search_known_rooms k ON k.room_id=o.room_id WHERE e.event_id IS NULL OR (e.room_id=o.room_id AND k.room_id IS NOT NULL)", [], |row| row.get(0))?)
        }).await?;
        drop(guard);
        Ok(IndexProgress {
            indexed_events: indexed,
            pending_events: pending,
        })
    }

    /// Capture immutable readers. New sync/index commits cannot move an
    /// existing page; an explicit refresh creates a new snapshot.
    pub async fn snapshot(
        &self,
        rooms: Vec<OwnedRoomId>,
        query: Option<String>,
        order: SearchOrder,
    ) -> Result<LocalSearchSnapshot> {
        let mut guard = self.store.search.lock().await;
        let index = guard
            .writer
            .as_ref()
            .ok_or_else(|| index_error("Search index is not prepared"))?;
        let query = query.map(|query| query.to_lowercase());
        let searcher = Arc::new(Mutex::new(Some(index.reader.searcher())));
        let fields = index.fields.clone();
        guard.snapshots.retain(|reader| reader.strong_count() > 0);
        guard.snapshots.push(Arc::downgrade(&searcher));
        Ok(LocalSearchSnapshot {
            searcher,
            fields,
            rooms,
            thread: None,
            query,
            order,
            before: None,
            finished: false,
            pending: VecDeque::new(),
            excluded_senders: self.excluded_senders.clone(),
        })
    }

    /// Enumerate effective stored text chronologically for a complete export.
    pub async fn snapshot_oldest(&self, rooms: Vec<OwnedRoomId>) -> Result<LocalSearchSnapshot> {
        self.snapshot(rooms, None, SearchOrder::Oldest).await
    }

    /// Search effective stored text, most recent first.
    pub async fn snapshot_newest(
        &self,
        rooms: Vec<OwnedRoomId>,
        query: String,
    ) -> Result<LocalSearchSnapshot> {
        self.snapshot(rooms, Some(query), SearchOrder::Newest).await
    }
}

/// Immutable encrypted-index view with keyset continuation, without offsets or
/// an account-wide result vector. Pages have no total-message/year limit.
pub struct LocalSearchSnapshot {
    searcher: Arc<SnapshotReader>,
    fields: Fields,
    rooms: Vec<OwnedRoomId>,
    thread: Option<OwnedEventId>,
    query: Option<String>,
    order: SearchOrder,
    before: Option<(u64, u64)>,
    finished: bool,
    // Export callers can emit small wire chunks without ranking the entire
    // remaining corpus again for every chunk. These are only addresses/keys;
    // bodies are decrypted on demand, and ordinary search does not prefetch.
    pending: VecDeque<((u64, u64), tantivy::DocAddress)>,
    excluded_senders: Vec<String>,
}

fn term(field: Field, text: &str) -> Box<dyn Query> {
    Box::new(TermQuery::new(
        Term::from_field_text(field, text),
        IndexRecordOption::Basic,
    ))
}
fn range(field: Field, value: u64, newer: bool) -> Box<dyn Query> {
    let bound = Bound::Excluded(Term::from_field_u64(field, value));
    Box::new(if newer {
        RangeQuery::new(bound, Bound::Unbounded)
    } else {
        RangeQuery::new(Bound::Unbounded, bound)
    })
}
impl LocalSearchSnapshot {
    /// Restrict this new snapshot to its root and replies before collecting a page.
    pub fn in_thread(mut self, root: OwnedEventId) -> Self {
        self.thread = Some(root);
        self
    }

    /// Read one bounded page; work is CPU/disk bound, so callers should run it
    /// on a blocking worker rather than an async runtime/UI thread.
    pub fn next_page(&mut self, page_size: usize) -> Result<LocalSearchPage> {
        let reader = self
            .searcher
            .lock()
            .unwrap_or_else(|error| error.into_inner());
        let searcher = reader.as_ref().ok_or(Error::StoreClosed)?;
        if self.rooms.is_empty() {
            self.finished = true;
            return Ok(LocalSearchPage {
                messages: Vec::new(),
                has_more: false,
            });
        }
        let page_size = page_size.clamp(1, 1024);
        let mut messages = Vec::with_capacity(page_size);
        let oldest = matches!(self.order, SearchOrder::Oldest);
        while messages.len() < page_size {
            if self.pending.is_empty() {
                if self.finished {
                    break;
                }
                let mut clauses: Vec<(Occur, Box<dyn Query>)> = Vec::new();
                if let Some(root) = &self.thread {
                    clauses.push((Occur::Must, term(self.fields.thread, root.as_str())));
                }
                if !self.rooms.is_empty() {
                    clauses.push((
                        Occur::Must,
                        Box::new(BooleanQuery::union(
                            self.rooms
                                .iter()
                                .map(|room| term(self.fields.room, room.as_str()))
                                .collect(),
                        )),
                    ));
                }
                if let Some(query) = &self.query {
                    let chars: Vec<_> = query.chars().collect();
                    let width = chars.len().min(3);
                    if width < 2 {
                        return Err(index_error("Search needs at least two characters"));
                    }
                    for gram in chars
                        .windows(width)
                        .map(|chars| chars.iter().collect::<String>())
                        .collect::<HashSet<_>>()
                    {
                        clauses.push((Occur::Must, term(self.fields.grams, &gram)));
                    }
                }
                if !self.excluded_senders.is_empty() {
                    clauses.push((
                        Occur::MustNot,
                        Box::new(TermSetQuery::new(
                            self.excluded_senders
                                .iter()
                                .map(|sender| Term::from_field_text(self.fields.sender, sender)),
                        )),
                    ));
                }
                if let Some((date, sequence)) = self.before {
                    let same_date: Box<dyn Query> = Box::new(TermQuery::new(
                        Term::from_field_u64(self.fields.date, date),
                        IndexRecordOption::Basic,
                    ));
                    let tie = BooleanQuery::intersection(vec![
                        same_date,
                        range(self.fields.sequence, sequence, oldest),
                    ]);
                    clauses.push((
                        Occur::Must,
                        Box::new(BooleanQuery::union(vec![
                            range(self.fields.date, date, oldest),
                            Box::new(tie),
                        ])),
                    ));
                }
                let query: Box<dyn Query> = if clauses.is_empty() {
                    Box::new(AllQuery)
                } else {
                    Box::new(BooleanQuery::new(clauses))
                };
                let take = if self.query.is_none() {
                    1024
                } else {
                    page_size - messages.len()
                };
                let hits = searcher
                    .search(
                        &query,
                        &TopDocs::with_limit(take).tweak_score(move |segment: &SegmentReader| {
                            let dates = segment
                                .fast_fields()
                                .u64("date")
                                .expect("fixed index schema")
                                .first_or_default_col(0);
                            let sequences = segment
                                .fast_fields()
                                .u64("sequence")
                                .expect("fixed index schema")
                                .first_or_default_col(0);
                            move |doc, _score| {
                                let key = (dates.get_val(doc), sequences.get_val(doc));
                                if oldest {
                                    (u64::MAX - key.0, u64::MAX - key.1)
                                } else {
                                    key
                                }
                            }
                        }),
                    )
                    .map_err(index_error)?;
                self.finished = hits.len() < take;
                self.pending.extend(hits);
            }
            let Some((mut key, address)) = self.pending.pop_front() else {
                break;
            };
            if oldest {
                key = (u64::MAX - key.0, u64::MAX - key.1);
            }
            self.before = Some(key);
            let doc: TantivyDocument = searcher.doc(address).map_err(index_error)?;
            let bytes = doc
                .get_first(self.fields.message)
                .and_then(|value| value.as_bytes())
                .ok_or_else(|| index_error("Missing indexed message"))?;
            let message: LocalSearchMessage = serde_json::from_slice(bytes)?;
            if message.event.sender().is_some_and(|sender| {
                self.excluded_senders
                    .iter()
                    .any(|excluded| excluded == sender.as_str())
            }) {
                continue;
            }
            if self
                .query
                .as_ref()
                .is_none_or(|query| message.body.to_lowercase().contains(query))
            {
                messages.push(message);
            }
        }
        Ok(LocalSearchPage {
            messages,
            has_more: !self.finished || !self.pending.is_empty(),
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use matrix_sdk_base::event_cache::store::EventCacheStore;
    use matrix_sdk_test::{async_test, event_factory::EventFactory};
    use ruma::{event_id, room_id, user_id};

    #[async_test]
    async fn test_export_small_pages_cross_prefetch_boundary_without_live_changes() {
        use serde_json::json;
        let root = tempfile::tempdir().unwrap();
        let store = SqliteEventCacheStore::open(root.path(), Some("synthetic-search-index-key"))
            .await
            .unwrap();
        let room = room_id!("!export:test");
        let event = |number, body: String| {
            TimelineEvent::from_plaintext(
                ruma::serde::Raw::new(&json!({
                    "type":"m.room.message", "event_id":format!("$item{number:04}"),
                    "sender":"@peer:test", "origin_server_ts":number,
                    "content":{"msgtype":"m.text","body":body}
                }))
                .unwrap()
                .cast_unchecked(),
            )
        };
        for number in 0..1200 {
            store
                .save_event(room, event(number, format!("Original {number}")))
                .await
                .unwrap();
        }
        let index = store.local_search_index(vec![room.to_owned()]);
        while index.catch_up_batch().await.unwrap().pending_events != 0 {}
        let mut snapshot = index.snapshot_oldest(vec![room.to_owned()]).await.unwrap();
        let first = snapshot.next_page(32).unwrap();
        assert_eq!(first.messages.len(), 32);
        assert!(first.has_more);
        assert_eq!(snapshot.pending.len(), 1024 - 32);
        store
            .save_event(room, event(100, "Changed after snapshot".into()))
            .await
            .unwrap();
        store
            .save_event(room, event(1200, "Arrived after snapshot".into()))
            .await
            .unwrap();
        while index.catch_up_batch().await.unwrap().pending_events != 0 {}
        let mut seen = first.messages;
        loop {
            let page = snapshot.next_page(32).unwrap();
            assert!(page.messages.len() <= 32);
            seen.extend(page.messages);
            if !page.has_more {
                break;
            }
        }
        assert_eq!(seen.len(), 1200);
        for (number, message) in seen.iter().enumerate() {
            assert_eq!(
                message.event.event_id().unwrap().as_str(),
                format!("$item{number:04}")
            );
            assert_eq!(message.body, format!("Original {number}"));
        }
        assert!(snapshot.next_page(32).unwrap().messages.is_empty());
    }

    #[async_test]
    async fn test_catch_up_indexes_a_readable_copy_of_an_unreadable_legacy_row() {
        use crate::utils::EncryptableStore;
        use serde_json::json;
        let root = tempfile::tempdir().unwrap();
        let store = SqliteEventCacheStore::open(root.path(), Some("synthetic-search-index-key"))
            .await
            .unwrap();
        let room = room_id!("!legacy:test");
        // `unsigned` can bundle another event. Nested this deep, the SDK
        // cannot read the stored event back as a JSON value.
        let mut nested = json!("deep");
        for _ in 0..124 {
            nested = json!([nested]);
        }
        let event = |id: &str, body: &str, unsigned: serde_json::Value| {
            TimelineEvent::from_plaintext(
                ruma::serde::Raw::new(&json!({
                    "type": "m.room.message", "event_id": id, "sender": "@peer:test",
                    "origin_server_ts": 1, "unsigned": unsigned,
                    "content": {"msgtype": "m.text", "body": body}
                }))
                .unwrap()
                .cast_unchecked(),
            )
        };
        let legacy = event("$legacy", "legacy message", json!({"nested": nested}));
        let unreadable = serde_json::to_vec(&legacy).unwrap();
        assert!(!can_be_read_back(&unreadable));
        store.save_event(room, legacy).await.unwrap();
        store
            .save_event(room, event("$after", "neighbour message", json!({})))
            .await
            .unwrap();
        // An earlier build stored the event as received, not the readable copy
        // that save_event stores now.
        let encryption = store.encryption.clone();
        store
            .write()
            .await
            .unwrap()
            .with_transaction(move |txn| -> Result<()> {
                let rows = txn
                    .prepare("SELECT event_id, content FROM events")?
                    .query_map([], |row| {
                        Ok((row.get::<_, Vec<u8>>(0)?, row.get::<_, Vec<u8>>(1)?))
                    })?
                    .collect::<rusqlite::Result<Vec<_>>>()?;
                let mut replaced = 0;
                for (row, content) in rows {
                    let stored = encryption.decode_event(&content)?;
                    if stored.event_id().is_some_and(|id| id == "$legacy") {
                        let original = encryption.encode_value(unreadable.clone())?;
                        txn.execute(
                            "UPDATE events SET content = ? WHERE event_id = ?",
                            params![original, row],
                        )?;
                        // A load of the row still decodes it.
                        encryption.decode_event(&original)?;
                        replaced += 1;
                    }
                }
                assert_eq!(replaced, 1);
                Ok(())
            })
            .await
            .unwrap();
        // Catch-up neither stops at the row nor leaves it unacknowledged: it
        // indexes a readable copy, and the event behind it as well.
        let index = store.local_search_index(vec![room.to_owned()]);
        while index.catch_up_batch().await.unwrap().pending_events != 0 {}
        for (query, id) in [("legacy", "$legacy"), ("neighbour", "$after")] {
            let page = index
                .snapshot_newest(vec![room.to_owned()], query.into())
                .await
                .unwrap()
                .next_page(10)
                .unwrap();
            assert_eq!(page.messages.len(), 1, "{query}");
            assert_eq!(page.messages[0].event.event_id().unwrap().as_str(), id);
            assert!(can_be_read_back(&serde_json::to_vec(&page.messages[0].event).unwrap()));
        }
    }

    #[async_test]
    async fn test_search_prefix_unicode_and_large_sender_exclusion() {
        let root = tempfile::tempdir().unwrap();
        let store = SqliteEventCacheStore::open(root.path(), Some("synthetic-search-index-key"))
            .await
            .unwrap();
        let room = room_id!("!unicode:test");
        let factory = EventFactory::new().sender(user_id!("@peer:test"));
        store
            .save_event(
                room,
                factory
                    .text_msg("İstanbul CAFÉ Straße 🐈‍⬛ 最後 application")
                    .event_id(event_id!("$unicode"))
                    .into_event(),
            )
            .await
            .unwrap();
        let index = store.local_search_index(vec![room.to_owned()]);
        assert_eq!(index.catch_up_batch().await.unwrap().pending_events, 0);
        for query in ["İSTANBUL", "caf", "STRAẞE", "🐈‍⬛", "最後", "applic"] {
            let page = index
                .snapshot_newest(vec![room.to_owned()], query.into())
                .await
                .unwrap()
                .next_page(100)
                .unwrap();
            assert_eq!(page.messages.len(), 1, "query {query}");
        }
        let excluded = std::iter::once("@peer:test".to_owned())
            .chain((0..4096).map(|number| format!("@ignored{number}:test")))
            .collect();
        let mut snapshot = index
            .excluding_senders(excluded)
            .snapshot_newest(vec![room.to_owned()], "applic".into())
            .await
            .unwrap();
        let page = snapshot.next_page(100).unwrap();
        assert!(page.messages.is_empty());
        assert!(!page.has_more);
        // The excluded event never entered the fetched candidate page.
        assert!(snapshot.before.is_none());
    }

    #[async_test]
    async fn test_search_revision_ignores_bundled_age_but_tracks_text_and_trust() {
        use matrix_sdk_base::deserialized_responses::{
            AlgorithmInfo, DecryptedRoomEvent, EncryptionInfo, UnsignedDecryptionResult,
            UnsignedEventLocation, VerificationLevel, VerificationState,
        };
        use serde_json::json;
        use std::collections::BTreeMap;
        let root = tempfile::tempdir().unwrap();
        let store = SqliteEventCacheStore::open(root.path(), Some("synthetic-search-index-key"))
            .await
            .unwrap();
        let room = room_id!("!edits:test");
        let info = |state| {
            Arc::new(EncryptionInfo {
                sender: user_id!("@peer:test").to_owned(),
                sender_device: None,
                forwarder: None,
                algorithm_info: AlgorithmInfo::MegolmV1AesSha2 {
                    curve25519_key: "fixture".into(),
                    sender_claimed_keys: Default::default(),
                    session_id: None,
                },
                verification_state: state,
            })
        };
        let event = |raw: &serde_json::Value, trust| {
            TimelineEvent::from_decrypted(
                DecryptedRoomEvent {
                    event: ruma::serde::Raw::new(raw).unwrap().cast_unchecked(),
                    encryption_info: info(VerificationState::Verified),
                    unsigned_encryption_info: Some(BTreeMap::from([(
                        UnsignedEventLocation::RelationsReplace,
                        UnsignedDecryptionResult::Decrypted(info(trust)),
                    )])),
                },
                None,
            )
        };
        let mut raw = json!({"type":"m.room.message","event_id":"$original","sender":"@peer:test","origin_server_ts":1,"content":{"msgtype":"m.text","body":"original"},"unsigned":{"age":10,"m.relations":{"m.replace":{"type":"m.room.message","event_id":"$edit","sender":"@peer:test","origin_server_ts":2,"content":{"msgtype":"m.text","body":"* current","m.new_content":{"msgtype":"m.text","body":"current"},"m.relates_to":{"rel_type":"m.replace","event_id":"$original"}},"unsigned":{"age":10}}}}});
        store
            .save_event(room, event(&raw, VerificationState::Verified))
            .await
            .unwrap();
        let index = store.local_search_index(vec![room.to_owned()]);
        let revision = index.change_revision().await.unwrap();
        raw["unsigned"]["age"] = json!(500);
        raw["unsigned"]["m.relations"]["m.replace"]["unsigned"]["age"] = json!(500);
        store
            .save_event(room, event(&raw, VerificationState::Verified))
            .await
            .unwrap();
        assert_eq!(index.change_revision().await.unwrap(), revision);
        store
            .save_event(
                room,
                event(
                    &raw,
                    VerificationState::Unverified(VerificationLevel::VerificationViolation),
                ),
            )
            .await
            .unwrap();
        let changed_trust = index.change_revision().await.unwrap();
        assert!(changed_trust > revision);
        raw["unsigned"]["m.relations"]["m.replace"]["content"]["m.new_content"]["body"] =
            json!("changed");
        store
            .save_event(
                room,
                event(
                    &raw,
                    VerificationState::Unverified(VerificationLevel::VerificationViolation),
                ),
            )
            .await
            .unwrap();
        assert!(index.change_revision().await.unwrap() > changed_trust);
    }

    #[async_test]
    async fn test_search_handle_preserves_events_from_rooms_joined_during_catch_up() {
        let root = tempfile::tempdir().unwrap();
        let store = SqliteEventCacheStore::open(root.path(), Some("synthetic-search-index-key"))
            .await
            .unwrap();
        let first = room_id!("!first:test");
        let later = room_id!("!joined-during-catch-up:test");
        let factory = EventFactory::new().sender(user_id!("@peer:test"));
        store
            .save_event(
                first,
                factory
                    .text_msg("initial searchable message")
                    .event_id(event_id!("$initial"))
                    .into_event(),
            )
            .await
            .unwrap();
        let older_handle = store.local_search_index(vec![first.to_owned()]);
        assert_eq!(
            older_handle.catch_up_batch().await.unwrap().pending_events,
            0
        );
        store
            .save_event(
                later,
                factory
                    .text_msg("new room searchable message")
                    .event_id(event_id!("$later"))
                    .into_event(),
            )
            .await
            .unwrap();
        // Finishes its known-room work but must retain the new room's key.
        assert_eq!(
            older_handle.catch_up_batch().await.unwrap().pending_events,
            0
        );
        let refreshed = store.local_search_index(vec![first.to_owned(), later.to_owned()]);
        assert_eq!(refreshed.catch_up_batch().await.unwrap().pending_events, 0);
        let mut snapshot = refreshed
            .snapshot_newest(vec![later.to_owned()], "searchable".into())
            .await
            .unwrap();
        let page = snapshot.next_page(100).unwrap();
        assert_eq!(page.messages.len(), 1);
        assert_eq!(
            page.messages[0].event.event_id(),
            Some(event_id!("$later"))
        );
    }
}

#[cfg(test)]
mod generation_tests {
    use super::*;

    #[test]
    fn local_search_generation_acknowledgements_and_room_scoped_relations() {
        let conn = rusqlite::Connection::open_in_memory().unwrap();
        conn.execute_batch("CREATE TABLE events(event_id BLOB PRIMARY KEY, room_id BLOB, content BLOB, rel_type TEXT, relates_to BLOB);
            INSERT INTO events VALUES (x'01', x'11', x'42', NULL, NULL);").unwrap();
        conn.execute_batch(include_str!(
            "../../migrations/event_cache_store/019_search_outbox.sql"
        ))
        .unwrap();
        conn.execute_batch(include_str!(
            "../../migrations/event_cache_store/021_scoped_search_relations.sql"
        ))
        .unwrap();
        conn.execute_batch(include_str!(
            "../../migrations/event_cache_store/022_search_generation.sql"
        ))
        .unwrap();
        let dirty = |queue: &str| {
            conn.prepare(&format!(
                "SELECT hex(event_id), hex(room_id) FROM {queue} ORDER BY event_id"
            ))
            .unwrap()
            .query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)))
            .unwrap()
            .collect::<rusqlite::Result<Vec<_>>>()
            .unwrap()
        };
        let legacy = "local_search_outbox";
        let current = "local_search_outbox_v5";
        // Old and new consumers acknowledge independently across a downgrade.
        conn.execute("DELETE FROM local_search_outbox", []).unwrap();
        assert_eq!(dirty(current), [("01".into(), "11".into())]);
        conn.execute_batch("INSERT INTO events(event_id,room_id,content,rel_type,relates_to) VALUES(x'02', x'22', x'42', 'm.replace', x'01');")
            .unwrap();
        assert_eq!(dirty(legacy), [("02".into(), "22".into())]);
        assert_eq!(
            dirty(current),
            [("01".into(), "11".into()), ("02".into(), "22".into())]
        );
        conn.execute("DELETE FROM local_search_outbox_v5", [])
            .unwrap();
        assert_eq!(dirty(legacy), [("02".into(), "22".into())]);
        // An UPDATE of an existing legacy dirty key must reach a new consumer.
        conn.execute_batch("UPDATE events SET content=x'43' WHERE event_id=x'02';")
            .unwrap();
        assert_eq!(dirty(current), [("02".into(), "22".into())]);
    }

    #[test]
    fn local_search_send_and_forget_retires_only_unused_legacy_tombstones() {
        let root = tempfile::tempdir().unwrap();
        let database = root.path().join("event-cache.sqlite3");
        let legacy = root.path().join("local-message-search-v4");
        let mut conn = rusqlite::Connection::open_in_memory().unwrap();
        conn.execute_batch("CREATE TABLE events(event_id BLOB PRIMARY KEY, room_id BLOB, content BLOB, rel_type TEXT, relates_to BLOB);").unwrap();
        conn.execute_batch(include_str!(
            "../../migrations/event_cache_store/019_search_outbox.sql"
        ))
        .unwrap();
        conn.execute_batch(include_str!(
            "../../migrations/event_cache_store/021_scoped_search_relations.sql"
        ))
        .unwrap();
        conn.execute_batch(include_str!(
            "../../migrations/event_cache_store/022_search_generation.sql"
        ))
        .unwrap();
        for id in 0..250 {
            conn.execute(
                "INSERT INTO events(event_id,room_id,content) VALUES (?,1,1)",
                [id],
            )
            .unwrap();
        }
        std::fs::create_dir(&legacy).unwrap();
        conn.execute("DELETE FROM events WHERE event_id <> 42", [])
            .unwrap();
        let prune = |conn: &mut rusqlite::Connection| {
            let txn = conn.transaction().unwrap();
            prune_legacy_tombstones(&txn, &database).unwrap();
            txn.commit().unwrap();
        };
        let count = |conn: &rusqlite::Connection, table: &str| {
            conn.query_row(&format!("SELECT COUNT(*) FROM {table}"), [], |row| {
                row.get::<_, u64>(0)
            })
            .unwrap()
        };
        prune(&mut conn);
        assert_eq!(count(&conn, "local_search_outbox"), 250);
        std::fs::remove_dir(legacy).unwrap();
        prune(&mut conn);
        assert_eq!(count(&conn, "local_search_outbox"), 1);
        assert_eq!(count(&conn, "local_search_legacy_tombstones"), 0);
        assert_eq!(
            count(&conn, "local_search_outbox_v5"),
            250,
            "current acknowledgements remain independent"
        );
    }

    #[tokio::test]
    async fn local_search_without_a_store_key_preserves_existing_indexes() {
        let account = tempfile::tempdir().unwrap();
        let legacy = account.path().join("local-message-search-v3");
        std::fs::create_dir(&legacy).unwrap();
        let store = SqliteEventCacheStore::open(account.path(), None).await.unwrap();
        assert!(store.local_search_index(Vec::new()).catch_up_batch().await.is_err());
        assert!(legacy.is_dir());
    }

    #[test]
    fn local_search_retirement_leaves_unrelated_files_and_active_writers_alone() {
        use tantivy::directory::{INDEX_WRITER_LOCK, MmapDirectory};
        let account = tempfile::tempdir().unwrap();
        let older = account.path().join("local-message-search-v3");
        let damaged = account.path().join("local-message-search-v4.damaged-123");
        let other = account.path().join("local-message-search-v4.damaged-notes");
        let future = account.path().join("local-message-search-v6");
        for path in [&older, &damaged, &other, &future] {
            std::fs::create_dir(path).unwrap();
        }
        let owner = MmapDirectory::open(&older).unwrap();
        let writer = owner.acquire_lock(&INDEX_WRITER_LOCK).unwrap();
        cleanup_obsolete_indexes(account.path()).unwrap();
        assert!(older.is_dir());
        drop(writer);
        drop(owner);
        cleanup_obsolete_indexes(account.path()).unwrap();
        assert!(!older.exists() && !damaged.exists());
        assert!(other.is_dir() && future.is_dir());
    }

    // An account upgraded from the v4 index opens search, and the old
    // directory is retired (on Windows this failed and search never opened).
    #[tokio::test]
    async fn local_search_opens_and_retires_an_older_index() {
        let account = tempfile::tempdir().unwrap();
        let older = account.path().join("local-message-search-v4");
        std::fs::create_dir(&older).unwrap();
        std::fs::write(older.join("meta.json"), b"{}").unwrap();
        let store = SqliteEventCacheStore::open(account.path(), Some("search secret"))
            .await
            .unwrap();
        store.local_search_index(Vec::new()).catch_up_batch().await.unwrap();
        assert!(!older.exists());
        assert!(account.path().join("local-message-search-v5").is_dir());
    }

    // Windows refuses to rename a directory while a file inside it is open.
    // Such an index is left for a later open instead of failing the cleanup.
    #[cfg(windows)]
    #[test]
    fn local_search_retirement_waits_for_files_open_in_an_old_index() {
        let account = tempfile::tempdir().unwrap();
        let older = account.path().join("local-message-search-v4");
        std::fs::create_dir(&older).unwrap();
        std::fs::write(older.join("segment.idx"), b"data").unwrap();
        let open = std::fs::File::open(older.join("segment.idx")).unwrap();
        assert!(!retire_index(&older).unwrap());
        cleanup_obsolete_indexes(account.path()).unwrap();
        assert!(older.is_dir());
        drop(open);
        cleanup_obsolete_indexes(account.path()).unwrap();
        assert!(!older.exists());
        assert!(std::fs::read_dir(account.path()).unwrap().next().is_none());
    }

    #[test]
    fn local_search_permission_failure_preserves_the_index() {
        use tantivy::directory::error::OpenReadError;
        let error = OpenReadError::wrap_io_error(
            std::io::ErrorKind::PermissionDenied.into(),
            "meta.json".into(),
        );
        assert!(!damaged_index(&error.into()));
    }
}
