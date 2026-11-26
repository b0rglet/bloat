// Bloat: offline context uses the SDK event store's actual timeline topology.
// SPDX-License-Identifier: Apache-2.0

use super::*;
use matrix_sdk_base::linked_chunk::OwnedLinkedChunkId;
use matrix_sdk_base::serde_helpers::extract_thread_root;
use std::collections::HashSet;

/// Continuation preserves the distinction between local history, a real server
/// gap, an unknown edge and a confirmed beginning. Tokens are never fabricated.
#[derive(Clone, Debug)]
pub enum ContextBoundary {
    /// Continue beside this stable event ID in the same stored timeline.
    Cached {
        timeline: OwnedLinkedChunkId,
        anchor: OwnedEventId,
    },
    /// A genuine backwards-pagination token from the stored SDK gap.
    Gap {
        timeline: OwnedLinkedChunkId,
        token: String,
    },
    /// Local topology has no continuation. Resolve /context when online;
    /// this is deliberately different from claiming the room is exhausted.
    Unknown { anchor: OwnedEventId },
    /// The SDK topology records the start of the timeline without a gap.
    End,
}

/// A bounded local page. Events are always in chronological timeline order.
#[derive(Clone, Debug)]
pub struct LocalContextPage {
    /// SDK events, decrypted according to the existing event store policy.
    pub events: Vec<Event>,
    /// Continuation in the requested direction.
    pub next: ContextBoundary,
}

/// Initial local context around an event.
#[derive(Clone, Debug)]
pub struct LocalEventContext {
    /// The requested event, retained even if its old topology was invalidated.
    pub target: Event,
    /// Surrounding events in stored timeline order, including the target.
    pub events: Vec<Event>,
    /// Older context boundary.
    pub before: ContextBoundary,
    /// Newer context boundary.
    pub after: ContextBoundary,
}

impl SqliteEventCacheStore {
    /// Retain events seen only through a focused network timeline, without
    /// inventing room chunk links or overwriting fresher sync data. Server
    /// redactions may replace an older copy but cannot be reversed by context.
    pub async fn retain_focused_events(&self, room: &RoomId, events: &[Event]) -> Result<()> {
        if events.is_empty() {
            return Ok(());
        }
        let room_key = self.encryption.encode_room_id(keys::EVENTS, room);
        let encryption = self.encryption.clone();
        let events = events.to_vec();
        self.write().await?.with_transaction(move |txn| -> Result<()> {
            let mut known = txn.prepare("SELECT 1 FROM events WHERE event_id = ?")?;
            let mut insert = txn.prepare(
                "INSERT INTO events(room_id,event_id,event_type,session_id,content,relates_to,rel_type,search_digest)
                 VALUES (?,?,?,?,?,?,?,?) ON CONFLICT(event_id) DO UPDATE SET
                 content=excluded.content, event_type=excluded.event_type, session_id=excluded.session_id,
                 relates_to=excluded.relates_to, rel_type=excluded.rel_type, search_digest=excluded.search_digest
                 WHERE events.room_id=excluded.room_id AND ?"
            )?;
            for event in events {
                let (Some(id), Some(ty)) = (event.event_id(), event.kind.event_type()) else { continue };
                let key = encryption.encode_event_id(keys::EVENTS, id);
                // Read only the marker. Unrelated unsigned fields are opaque.
                #[derive(serde::Deserialize)]
                struct RedactionMarker { redacted_because: Option<serde::de::IgnoredAny> }
                let redacted = event.raw().get_field::<RedactionMarker>("unsigned").ok().flatten()
                    .is_some_and(|unsigned| unsigned.redacted_because.is_some());
                if !redacted && known.exists([&key])? {
                    continue;
                }
                let encoded = encryption.encode_event(&event)?;
                insert.execute((
                    &room_key, key, encryption.encode_key(keys::EVENTS, ty),
                    event.kind.session_id().map(|id| encryption.encode_key(keys::EVENTS, id)),
                    encoded.content, encoded.relates_to, encoded.rel_type, encoded.search_digest, redacted,
                ))?;
            }
            Ok(())
        }).await?;
        self.search_changes.notify_one();
        Ok(())
    }

    /// Open persisted history without a network request. Each side loads at
    /// most 200 events; every remaining event is reachable through a cursor.
    pub async fn local_event_context(
        &self,
        room_id: &RoomId,
        event_id: &EventId,
        context: u16,
        force_thread: bool,
    ) -> Result<Option<LocalEventContext>> {
        let room = room_id.to_owned();
        let event_id = event_id.to_owned();
        let encryption = self.encryption.clone();
        self.read()
            .await?
            .with_transaction::<_, Error, _>(move |txn| {
                let room_key = encryption.encode_room_id(keys::EVENTS, &room);
                let event_key = encryption.encode_event_id(keys::EVENTS, &event_id);
                let content: Option<Vec<u8>> = txn
                    .query_row(
                        "SELECT content FROM events WHERE room_id = ? AND event_id = ?",
                        (&room_key, &event_key),
                        |row| row.get(0),
                    )
                    .optional()?;
                let Some(content) = content else {
                    return Ok(None);
                };
                let target = search::hydrate_current_edit(
                    txn,
                    &encryption,
                    &room,
                    &encryption.decode_event(&content)?,
                )?;
                let thread = extract_thread_root(target.raw())
                    .or_else(|| force_thread.then(|| event_id.clone()));
                let mut timelines = Vec::new();
                if let Some(thread) = thread {
                    timelines.push(OwnedLinkedChunkId::Thread(room.clone(), thread));
                }
                timelines.push(OwnedLinkedChunkId::Room(room.clone()));
                let mut timeline = None;
                for candidate in timelines {
                    let key =
                        encryption.encode_linked_chunk(keys::LINKED_CHUNKS, &candidate.as_ref());
                    if txn
                        .query_row(
                            "SELECT 1 FROM event_chunks WHERE linked_chunk_id = ? AND event_id = ?",
                            (&key, &event_key),
                            |_| Ok(()),
                        )
                        .optional()?
                        .is_some()
                    {
                        timeline = Some(candidate);
                        break;
                    }
                }
                let Some(timeline) = timeline else {
                    return Ok(Some(LocalEventContext {
                        events: vec![target.clone()],
                        target,
                        before: ContextBoundary::Unknown {
                            anchor: event_id.clone(),
                        },
                        after: ContextBoundary::Unknown { anchor: event_id },
                    }));
                };
                let before = load_page(
                    txn,
                    &encryption,
                    timeline.clone(),
                    event_id.clone(),
                    false,
                    context,
                )?;
                let after = load_page(txn, &encryption, timeline, event_id, true, context)?;
                let mut events = before.events;
                events.push(target.clone());
                events.extend(after.events);
                Ok(Some(LocalEventContext {
                    target,
                    events,
                    before: before.next,
                    after: after.next,
                }))
            })
            .await
    }

    /// Continue from a stable event within its stored room or thread chunks.
    pub async fn local_context_page(
        &self,
        timeline: OwnedLinkedChunkId,
        anchor: OwnedEventId,
        forward: bool,
        limit: u16,
    ) -> Result<LocalContextPage> {
        let encryption = self.encryption.clone();
        self.read()
            .await?
            .with_transaction::<_, Error, _>(move |txn| {
                load_page(txn, &encryption, timeline, anchor, forward, limit)
            })
            .await
    }
}

fn load_page(
    txn: &Transaction<'_>,
    encryption: &Encryption,
    timeline: OwnedLinkedChunkId,
    anchor: OwnedEventId,
    forward: bool,
    limit: u16,
) -> Result<LocalContextPage> {
    let limit = usize::from(limit.min(200));
    let timeline_key = encryption.encode_linked_chunk(keys::LINKED_CHUNKS, &timeline.as_ref());
    let event_key = encryption.encode_event_id(keys::EVENTS, &anchor);
    let room_key = encryption.encode_room_id(keys::EVENTS, timeline.room_id());
    let position: Option<(u64, i64)> = txn.query_row(
        "SELECT chunk_id, position FROM event_chunks WHERE linked_chunk_id = ? AND event_id = ?",
        (&timeline_key, event_key), |row| Ok((row.get(0)?, row.get(1)?)),
    ).optional()?;
    let Some((mut chunk, mut position)) = position else {
        return Ok(LocalContextPage {
            events: Vec::new(),
            next: ContextBoundary::Unknown { anchor },
        });
    };
    let mut events = Vec::new();
    let mut boundary_anchor = anchor;
    let mut visited = HashSet::new();
    let next = loop {
        if events.len() == limit {
            break ContextBoundary::Cached {
                timeline,
                anchor: boundary_anchor,
            };
        }
        if !visited.insert(chunk) {
            return Err(Error::InvalidData {
                details: "Stored context contains a cycle".into(),
            });
        }
        let metadata: Option<(Option<u64>, Option<u64>, String)> = txn.query_row(
            "SELECT previous, next, type FROM linked_chunks WHERE linked_chunk_id = ? AND id = ?",
            (&timeline_key, chunk), |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)),
        ).optional()?;
        let Some((previous, next, kind)) = metadata else {
            break ContextBoundary::Unknown {
                anchor: boundary_anchor,
            };
        };
        if kind == CHUNK_TYPE_GAP_TYPE_STRING {
            // Stored room/thread gaps contain backwards tokens. Forward reads
            // resolve context instead of sending a backward token to /messages.
            if forward {
                break ContextBoundary::Unknown {
                    anchor: boundary_anchor,
                };
            }
            let gap =
                txn.load_gap_content(encryption, &timeline_key, ChunkIdentifier::new(chunk))?;
            break ContextBoundary::Gap {
                timeline,
                token: gap.token,
            };
        }
        if kind != CHUNK_TYPE_EVENT_TYPE_STRING {
            return Err(Error::InvalidData {
                details: "Stored context has an invalid chunk type".into(),
            });
        }
        let sql = if forward {
            "SELECT e.content FROM event_chunks c JOIN events e ON e.event_id = c.event_id WHERE c.linked_chunk_id = ? AND c.chunk_id = ? AND c.position > ? AND e.room_id = ? ORDER BY c.position ASC LIMIT ?"
        } else {
            "SELECT e.content FROM event_chunks c JOIN events e ON e.event_id = c.event_id WHERE c.linked_chunk_id = ? AND c.chunk_id = ? AND c.position < ? AND e.room_id = ? ORDER BY c.position DESC LIMIT ?"
        };
        let mut statement = txn.prepare(sql)?;
        let mut rows = statement.query((
            &timeline_key,
            chunk,
            position,
            &room_key,
            limit - events.len(),
        ))?;
        while let Some(row) = rows.next()? {
            let event = search::hydrate_current_edit(
                txn,
                encryption,
                timeline.room_id(),
                &encryption.decode_event(&row.get::<_, Vec<u8>>(0)?)?,
            )?;
            let id = event.event_id().ok_or_else(|| Error::InvalidData {
                details: "Stored context event has no identifier".into(),
            })?;
            boundary_anchor = id.to_owned();
            events.push(event);
        }
        if events.len() == limit {
            break ContextBoundary::Cached {
                timeline,
                anchor: boundary_anchor,
            };
        }
        match if forward { next } else { previous } {
            Some(id) => {
                chunk = id;
                position = if forward { -1 } else { i64::MAX };
            }
            None if forward => {
                break ContextBoundary::Unknown {
                    anchor: boundary_anchor,
                };
            }
            None => break ContextBoundary::End,
        }
    };
    if !forward {
        events.reverse();
    }
    Ok(LocalContextPage { events, next })
}

#[cfg(test)]
mod tests {
    use super::*;
    use matrix_sdk_test::{async_test, event_factory::EventFactory};
    use ruma::{event_id, room_id, user_id};

    #[async_test]
    async fn test_offline_context_hydrates_far_edits_and_removes_redacted_bundles() {
        use ruma::{events::room::message::RoomMessageEventContentWithoutRelation, serde::Raw};
        let root = tempfile::tempdir().unwrap();
        let store = SqliteEventCacheStore::open(root.path(), Some("synthetic-offline-context-key"))
            .await
            .unwrap();
        let room = room_id!("!history:test");
        let target = event_id!("$original");
        let edit_id = event_id!("$far-edit");
        let factory = EventFactory::new()
            .room(room)
            .sender(user_id!("@peer:test"));
        let original = factory
            .text_msg("Original text")
            .event_id(target)
            .into_event();
        let edit = factory
            .text_msg("* Current text")
            .event_id(edit_id)
            .edit(
                target,
                RoomMessageEventContentWithoutRelation::text_plain("Current text"),
            )
            .into_event();
        store.save_event(room, original).await.unwrap();
        // The replacement need not be in the surrounding linked chunks at all.
        store.save_event(room, edit).await.unwrap();
        let context = store
            .local_event_context(room, target, 0, false)
            .await
            .unwrap()
            .unwrap();
        assert_eq!(context.events.len(), 1);
        assert_eq!(context.target.event_id(), Some(target));
        let raw: serde_json::Value =
            serde_json::from_str(context.target.raw().json().get()).unwrap();
        assert_eq!(
            raw["unsigned"]["m.relations"]["m.replace"]["content"]["m.new_content"]["body"],
            "Current text"
        );
        // A previously bundled copy must not resurrect an edit whose stored
        // event has since been redacted and lost its relation metadata.
        store.save_event(room, context.target).await.unwrap();
        let redacted = serde_json::json!({"type":"m.room.message", "event_id":edit_id, "sender":"@peer:test", "origin_server_ts":9000, "content":{}, "unsigned":{"redacted_because":{"type":"m.room.redaction","event_id":"$redaction","sender":"@peer:test","origin_server_ts":9001,"content":{}}}});
        store
            .save_event(
                room,
                TimelineEvent::from_plaintext(Raw::new(&redacted).unwrap().cast_unchecked()),
            )
            .await
            .unwrap();
        let context = store
            .local_event_context(room, target, 0, false)
            .await
            .unwrap()
            .unwrap();
        let raw: serde_json::Value =
            serde_json::from_str(context.target.raw().json().get()).unwrap();
        assert!(raw["unsigned"]["m.relations"]["m.replace"].is_null());
        assert_eq!(raw["content"]["body"], "Original text");
    }

    fn events(start: usize, count: usize) -> Vec<Event> {
        let factory = EventFactory::new()
            .room(room_id!("!history:test"))
            .sender(user_id!("@peer:test"));
        (start..start + count)
            .map(|i| {
                factory
                    .text_msg(format!("Message {i}"))
                    .event_id(&OwnedEventId::try_from(format!("$event-{i:04}")).unwrap())
                    .into_event()
            })
            .collect()
    }

    #[async_test]
    async fn test_context_reopens_and_pages_across_nonsequential_chunk_ids() {
        let root = tempfile::tempdir().unwrap();
        let store = SqliteEventCacheStore::open(root.path(), Some("synthetic-offline-context-key"))
            .await
            .unwrap();
        let room = room_id!("!history:test");
        for (i, id) in [42, 7, 99].into_iter().enumerate() {
            store
                .handle_linked_chunk_updates(
                    LinkedChunkId::Room(room),
                    vec![
                        Update::NewItemsChunk {
                            previous: [None, Some(42), Some(7)][i].map(ChunkIdentifier::new),
                            new: ChunkIdentifier::new(id),
                            next: None,
                        },
                        Update::PushItems {
                            at: Position::new(ChunkIdentifier::new(id), 0),
                            items: events(i * 250, 250),
                        },
                    ],
                )
                .await
                .unwrap();
        }
        store.close().await.unwrap();
        let store = SqliteEventCacheStore::open(root.path(), Some("synthetic-offline-context-key"))
            .await
            .unwrap();
        let context = store
            .local_event_context(room, event_id!("$event-0375"), 10, false)
            .await
            .unwrap()
            .unwrap();
        assert_eq!(
            context
                .events
                .iter()
                .map(|event| event.event_id().unwrap().as_str())
                .collect::<Vec<_>>(),
            (365..386)
                .map(|i| format!("$event-{i:04}"))
                .collect::<Vec<_>>()
        );
        let mut before = context.before;
        let mut older = Vec::new();
        while let ContextBoundary::Cached { timeline, anchor } = before {
            let page = store
                .local_context_page(timeline, anchor, false, 200)
                .await
                .unwrap();
            assert!(page.events.len() <= 200);
            older.splice(
                0..0,
                page.events
                    .iter()
                    .map(|event| event.event_id().unwrap().to_string()),
            );
            before = page.next;
        }
        assert!(matches!(before, ContextBoundary::End));
        assert_eq!(
            older,
            (0..365)
                .map(|i| format!("$event-{i:04}"))
                .collect::<Vec<_>>()
        );
        let mut after = context.after;
        let mut newer = Vec::new();
        while let ContextBoundary::Cached { timeline, anchor } = after {
            let page = store
                .local_context_page(timeline, anchor, true, 200)
                .await
                .unwrap();
            newer.extend(
                page.events
                    .iter()
                    .map(|event| event.event_id().unwrap().to_string()),
            );
            after = page.next;
        }
        assert_eq!(
            newer,
            (386..750)
                .map(|i| format!("$event-{i:04}"))
                .collect::<Vec<_>>()
        );
        assert!(
            matches!(after, ContextBoundary::Unknown { .. }),
            "local live tail does not establish the server's end"
        );
    }

    #[async_test]
    async fn test_gaps_are_not_crossed_and_orphaned_events_still_open() {
        let root = tempfile::tempdir().unwrap();
        let store = SqliteEventCacheStore::open(root.path(), Some("synthetic-offline-context-key"))
            .await
            .unwrap();
        let room = room_id!("!history:test");
        store
            .handle_linked_chunk_updates(
                LinkedChunkId::Room(room),
                vec![
                    Update::NewItemsChunk {
                        previous: None,
                        new: ChunkIdentifier::new(1),
                        next: None,
                    },
                    Update::PushItems {
                        at: Position::new(ChunkIdentifier::new(1), 0),
                        items: events(0, 2),
                    },
                    Update::NewGapChunk {
                        previous: Some(ChunkIdentifier::new(1)),
                        new: ChunkIdentifier::new(2),
                        next: None,
                        gap: Gap {
                            token: "actual-server-backwards-token".into(),
                        },
                    },
                    Update::NewItemsChunk {
                        previous: Some(ChunkIdentifier::new(2)),
                        new: ChunkIdentifier::new(3),
                        next: None,
                    },
                    Update::PushItems {
                        at: Position::new(ChunkIdentifier::new(3), 0),
                        items: events(10, 2),
                    },
                ],
            )
            .await
            .unwrap();
        let right = store
            .local_event_context(room, event_id!("$event-0010"), 30, false)
            .await
            .unwrap()
            .unwrap();
        assert_eq!(right.events.len(), 2);
        assert!(
            matches!(right.before, ContextBoundary::Gap { token, .. } if token == "actual-server-backwards-token")
        );
        let left = store
            .local_event_context(room, event_id!("$event-0001"), 30, false)
            .await
            .unwrap()
            .unwrap();
        assert_eq!(left.events.len(), 2);
        assert!(matches!(left.after, ContextBoundary::Unknown { .. }));
        store
            .save_event(room, events(999, 1).remove(0))
            .await
            .unwrap();
        let orphan = store
            .local_event_context(room, event_id!("$event-0999"), 30, false)
            .await
            .unwrap()
            .unwrap();
        assert_eq!(orphan.events.len(), 1);
        assert!(matches!(orphan.before, ContextBoundary::Unknown { .. }));
        assert!(matches!(orphan.after, ContextBoundary::Unknown { .. }));
    }

    #[async_test]
    async fn test_reply_context_uses_its_thread_topology() {
        let root = tempfile::tempdir().unwrap();
        let store = SqliteEventCacheStore::open(root.path(), Some("synthetic-offline-context-key"))
            .await
            .unwrap();
        let room = room_id!("!history:test");
        let root_id = event_id!("$thread-root");
        let reply_id = event_id!("$thread-reply");
        let factory = EventFactory::new()
            .room(room)
            .sender(user_id!("@peer:test"));
        let root = factory.text_msg("Root").event_id(root_id).into_event();
        let reply = factory
            .text_msg("Reply")
            .event_id(reply_id)
            .in_thread(root_id, root_id)
            .into_event();
        for (timeline, items) in [
            (
                LinkedChunkId::Room(room),
                vec![root.clone(), events(1, 1).remove(0), reply.clone()],
            ),
            (LinkedChunkId::Thread(room, root_id), vec![root, reply]),
        ] {
            store
                .handle_linked_chunk_updates(
                    timeline,
                    vec![
                        Update::NewItemsChunk {
                            previous: None,
                            new: ChunkIdentifier::new(0),
                            next: None,
                        },
                        Update::PushItems {
                            at: Position::new(ChunkIdentifier::new(0), 0),
                            items,
                        },
                    ],
                )
                .await
                .unwrap();
        }
        let context = store
            .local_event_context(room, reply_id, 20, false)
            .await
            .unwrap()
            .unwrap();
        assert_eq!(
            context
                .events
                .iter()
                .map(|event| event.event_id().unwrap().as_str())
                .collect::<Vec<_>>(),
            [root_id.as_str(), reply_id.as_str()]
        );
        assert_eq!(
            extract_thread_root(context.target.raw()).as_deref(),
            Some(root_id)
        );
    }

    // The SDK keeps an event as raw JSON even when it cannot read it back from
    // the store: nested deeper than serde_json's 128 levels, or holding a
    // number outside f64. One of them must not reject the events retained in
    // the same transaction, and each stored copy must be readable.
    #[async_test]
    async fn test_retaining_events_the_sdk_cannot_read_back_keeps_the_batch() {
        use ruma::serde::Raw;
        let root = tempfile::tempdir().unwrap();
        let store = SqliteEventCacheStore::open(root.path(), Some("synthetic-offline-context-key"))
            .await
            .unwrap();
        let room = room_id!("!history:test");
        let nested = format!("{}{{}}{}", "{\"a\":".repeat(130), "}".repeat(130));
        let event = |id: &str, fields: String| {
            let json = format!(
                r#"{{"event_id":"{id}","sender":"@peer:test","origin_server_ts":1,{fields}}}"#
            );
            TimelineEvent::from_plaintext(Raw::from_json(
                serde_json::value::RawValue::from_string(json).unwrap(),
            ))
        };
        let text = r#""type":"m.room.message","content":{"msgtype":"m.text","body":"text"}"#;
        let events = [
            event("$before", text.to_owned()),
            event("$content", format!(r#""type":"org.example.custom","content":{nested}"#)),
            event("$unsigned", format!(r#"{text},"unsigned":{nested}"#)),
            event(
                "$number",
                r#""type":"m.room.message","content":{"msgtype":"m.text","body":"n","n":1e999}"#
                    .to_owned(),
            ),
            event("$after", text.to_owned()),
        ];
        for unparseable in &events[1..4] {
            assert!(serde_json::from_str::<serde_json::Value>(unparseable.raw().json().get()).is_err());
        }
        store.retain_focused_events(room, &events).await.unwrap();
        let stored = |id: &'static str| {
            let store = &store;
            async move {
                let id = EventId::parse(id).unwrap();
                let event = store.find_event(room, &id).await.unwrap().unwrap();
                serde_json::from_str::<serde_json::Value>(event.raw().json().get()).unwrap()
            }
        };
        for id in ["$before", "$after"] {
            assert_eq!(stored(id).await["content"]["body"], "text", "{id}");
        }
        // Unreadable `unsigned` data does not cost the message its own text.
        let unsigned = stored("$unsigned").await;
        assert_eq!(unsigned["content"]["body"], "text");
        assert!(unsigned.get("unsigned").is_none());
        for (id, kind) in [("$content", "org.example.custom"), ("$number", "m.room.message")] {
            let event = stored(id).await;
            assert_eq!(event["content"], serde_json::json!({}), "{id}");
            assert_eq!(event["type"], kind, "{id}");
            assert_eq!(event["sender"], "@peer:test", "{id}");
        }
    }
}
