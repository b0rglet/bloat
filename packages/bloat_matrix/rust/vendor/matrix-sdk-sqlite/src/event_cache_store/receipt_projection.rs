// Bloat: project unthreaded receipts onto persisted thread positions.
// SPDX-License-Identifier: Apache-2.0

use super::*;
use std::collections::HashMap;

impl SqliteEventCacheStore {
    /// Last known reply at or before a room-wide read receipt, for each
    /// requested thread. Compare actual room topology, never timestamps. The
    /// root is not a thread position: it is read in the room, and a thread with
    /// no reply before the receipt has nothing in it that the receipt read.
    pub async fn thread_positions_at_room_receipt(
        &self,
        room: &RoomId,
        receipt: &EventId,
        threads: Vec<OwnedEventId>,
    ) -> Result<Vec<(OwnedEventId, OwnedEventId)>> {
        if threads.is_empty() {
            return Ok(Vec::new());
        }
        let encryption = self.encryption.clone();
        let timeline =
            encryption.encode_linked_chunk(keys::LINKED_CHUNKS, &LinkedChunkId::Room(room));
        let room = encryption.encode_room_id(keys::EVENTS, room);
        let receipt = encryption.encode_event_id(keys::EVENTS, receipt);
        self.read().await?.with_transaction(move |txn| -> Result<_> {
            let anchor: Option<(u64, u64)> = txn.query_row(
                "SELECT chunk_id, position FROM event_chunks WHERE linked_chunk_id=? AND event_id=?",
                (&timeline, receipt), |row| Ok((row.get(0)?, row.get(1)?)),
            ).optional()?;
            let Some((head, position)) = anchor else { return Ok(Vec::new()) };
            let mut earlier = HashMap::new();
            let mut chunk = Some(head);
            let mut previous = txn.prepare_cached(
                "SELECT previous FROM linked_chunks WHERE linked_chunk_id=? AND id=?"
            )?;
            while let Some(id) = chunk {
                let rank = earlier.len();
                if earlier.insert(id, rank).is_some() {
                    return Err(Error::InvalidData { details: "Stored room timeline contains a cycle".into() });
                }
                chunk = previous.query_row((&timeline, id), |row| row.get(0))?;
            }
            // Enumerate indexed relation positions only. Fetch/decrypt exactly
            // one event body per affected thread, even for long room histories.
            let mut candidates = txn.prepare_cached(
                "SELECT c.chunk_id,c.position,c.event_id FROM events e JOIN event_chunks c ON c.event_id=e.event_id
                 WHERE c.linked_chunk_id=?1 AND e.room_id=?2 AND e.relates_to=?3 AND e.rel_type='m.thread'"
            )?;
            let mut content = txn.prepare_cached("SELECT content FROM events WHERE room_id=? AND event_id=?")?;
            let mut results = Vec::new();
            for root in threads {
                let key = encryption.encode_event_id(keys::EVENTS, &root);
                let mut rows = candidates.query((&timeline, &room, key))?;
                let mut best = None;
                while let Some(row) = rows.next()? {
                    let chunk: u64 = row.get(0)?;
                    let offset: u64 = row.get(1)?;
                    let Some(&rank) = earlier.get(&chunk) else { continue };
                    if chunk == head && offset > position { continue; }
                    let order = (std::cmp::Reverse(rank), offset);
                    if best.as_ref().is_none_or(|(prior, _)| order > *prior) {
                        best = Some((order, row.get::<_, Vec<u8>>(2)?));
                    }
                }
                if let Some((_, event_key)) = best {
                    let bytes: Vec<u8> = content.query_row((&room, event_key), |row| row.get(0))?;
                    if let Some(id) = encryption.decode_event(&bytes)?.event_id() {
                        results.push((root, id.to_owned()));
                    }
                }
            }
            Ok(results)
        }).await
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use matrix_sdk_test::{async_test, event_factory::EventFactory};
    use ruma::{event_id, room_id, user_id};

    #[async_test]
    async fn test_global_receipt_maps_to_only_the_replies_it_covers() {
        let dir = tempfile::tempdir().unwrap();
        let store = SqliteEventCacheStore::open(dir.path(), Some("receipt-test"))
            .await
            .unwrap();
        let room = room_id!("!room:example.org");
        let root = event_id!("$root");
        let f = EventFactory::new()
            .room(room)
            .sender(user_id!("@peer:example.org"));
        let first = event_id!("$first");
        let marker = event_id!("$marker");
        let second = event_id!("$second");
        for (chunk, previous, events) in [
            (
                42,
                None,
                vec![
                    f.text_msg("root").event_id(root).into_event(),
                    f.text_msg("before")
                        .event_id(first)
                        .in_thread(root, root)
                        .into_event(),
                ],
            ),
            (
                7,
                Some(42),
                vec![
                    f.text_msg("room-wide boundary")
                        .event_id(marker)
                        .into_event(),
                    f.text_msg("after")
                        .event_id(second)
                        .in_thread(root, first)
                        .into_event(),
                ],
            ),
        ] {
            store
                .handle_linked_chunk_updates(
                    LinkedChunkId::Room(room),
                    vec![
                        Update::NewItemsChunk {
                            previous: previous.map(ChunkIdentifier::new),
                            new: ChunkIdentifier::new(chunk),
                            next: None,
                        },
                        Update::PushItems {
                            at: Position::new(ChunkIdentifier::new(chunk), 0),
                            items: events,
                        },
                    ],
                )
                .await
                .unwrap();
        }
        for (boundary, end) in [(marker, Some(first)), (second, Some(second)), (root, None)] {
            let result = store
                .thread_positions_at_room_receipt(
                    room,
                    boundary,
                    vec![root.to_owned(), event_id!("$other").to_owned()],
                )
                .await
                .unwrap();
            // A receipt on the root reads no reply, so the thread gets none.
            let expected = end.map(|end| (root.to_owned(), end.to_owned()));
            assert_eq!(result, expected.into_iter().collect::<Vec<_>>());
        }
        assert!(
            store
                .thread_positions_at_room_receipt(
                    room,
                    event_id!("$unknown"),
                    vec![root.to_owned()]
                )
                .await
                .unwrap()
                .is_empty()
        );
    }

    /// Older versions counted a thread's root as unread, so a thread opened on
    /// a message without replies was saved as unread. It is never listed.
    #[async_test]
    async fn test_unread_threads_lists_only_threads_with_replies() {
        let dir = tempfile::tempdir().unwrap();
        let store = SqliteEventCacheStore::open(dir.path(), Some("receipt-test"))
            .await
            .unwrap();
        let room = room_id!("!room:example.org");
        let lonely = event_id!("$lonely");
        let answered = event_id!("$answered");
        let f = EventFactory::new()
            .room(room)
            .sender(user_id!("@peer:example.org"));
        store
            .handle_linked_chunk_updates(
                LinkedChunkId::Room(room),
                vec![
                    Update::NewItemsChunk {
                        previous: None,
                        new: ChunkIdentifier::new(0),
                        next: None,
                    },
                    Update::PushItems {
                        at: Position::new(ChunkIdentifier::new(0), 0),
                        items: vec![
                            f.text_msg("lonely").event_id(lonely).into_event(),
                            f.text_msg("answered").event_id(answered).into_event(),
                            f.text_msg("reply")
                                .event_id(event_id!("$reply"))
                                .in_thread(answered, answered)
                                .into_event(),
                        ],
                    },
                ],
            )
            .await
            .unwrap();
        for root in [lonely, answered] {
            let mut info = store.load_thread_info(room, root).await.unwrap();
            info.read_receipts.num_unread = 1;
            store.update_thread_info(room, root, &info).await.unwrap();
        }
        let listed = store.unread_threads(room).await.unwrap();
        assert_eq!(
            listed.into_iter().map(|(root, _)| root).collect::<Vec<_>>(),
            vec![answered.to_owned()]
        );
    }
}
