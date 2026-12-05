// Bloat: what redacted messages showed, kept while the user asks for it.
// SPDX-License-Identifier: Apache-2.0

use super::*;
use serde_json::value::RawValue;

impl SqliteEventCacheStore {
    /// Keeps `content`, the content `event` in `room` showed when it was
    /// redacted. The first content kept for an event stays. It is encrypted
    /// like event content and removed with the event. `still_keeping` is
    /// asked once the write connection is held; when it says no, nothing is
    /// kept.
    pub async fn keep_redacted_content(
        &self,
        room: &RoomId,
        event: &EventId,
        content: &RawValue,
        still_keeping: impl FnOnce() -> bool + Send + 'static,
    ) -> Result<()> {
        let encryption = self.encryption.clone();
        let room = encryption.encode_room_id(keys::EVENTS, room);
        let event = encryption.encode_event_id(keys::EVENTS, event);
        let content = encryption.encode_value(content.get().as_bytes().to_vec())?;
        self.write()
            .await?
            .with_transaction(move |txn| -> Result<_> {
                // Asked again while holding the write connection, which
                // erasing also takes: once keeping is off and erasing has
                // begun, nothing is kept after it.
                if !still_keeping() {
                    return Ok(());
                }
                txn.execute(
                    "INSERT INTO bloat_kept_redactions(event_id, room_id, content) VALUES (?, ?, ?)
                     ON CONFLICT(event_id) DO NOTHING",
                    (event, room, content),
                )?;
                Ok(())
            })
            .await
    }

    /// The content kept for each of `events` in `room` that has one.
    pub async fn kept_redacted_contents(
        &self,
        room: &RoomId,
        events: Vec<OwnedEventId>,
    ) -> Result<Vec<(OwnedEventId, Box<RawValue>)>> {
        if events.is_empty() {
            return Ok(Vec::new());
        }
        let encryption = self.encryption.clone();
        let room = encryption.encode_room_id(keys::EVENTS, room);
        self.read()
            .await?
            .with_transaction(move |txn| -> Result<_> {
                let mut query = txn.prepare_cached(
                    "SELECT content FROM bloat_kept_redactions WHERE event_id=? AND room_id=?",
                )?;
                let mut kept = Vec::new();
                for event in events {
                    let key = encryption.encode_event_id(keys::EVENTS, &event);
                    let Some(bytes) = query
                        .query_row((key, &room), |row| row.get::<_, Vec<u8>>(0))
                        .optional()?
                    else {
                        continue;
                    };
                    let text = String::from_utf8(encryption.decode_value(&bytes)?.into_owned())
                        .map_err(|error| Error::InvalidData { details: error.to_string() })?;
                    kept.push((event, RawValue::from_string(text)?));
                }
                Ok(kept)
            })
            .await
    }

    /// Erases every kept content.
    pub async fn forget_kept_redactions(&self) -> Result<()> {
        self.write()
            .await?
            .with_transaction(|txn| -> Result<_> {
                txn.execute("DELETE FROM bloat_kept_redactions", ())?;
                Ok(())
            })
            .await
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use matrix_sdk_test::{async_test, event_factory::EventFactory};
    use ruma::{event_id, room_id, user_id};

    #[async_test]
    async fn test_kept_content_is_encrypted_scoped_and_removed_with_its_event() {
        let dir = tempfile::tempdir().unwrap();
        let store = SqliteEventCacheStore::open(dir.path(), Some("kept-test")).await.unwrap();
        let room = room_id!("!room:example.org");
        let other = room_id!("!other:example.org");
        let event = event_id!("$deleted");
        let f = EventFactory::new().room(room).sender(user_id!("@peer:example.org"));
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
                        items: vec![f.text_msg("hello").event_id(event).into_event()],
                    },
                ],
            )
            .await
            .unwrap();
        let content = RawValue::from_string(r#"{"msgtype":"m.text","body":"secret words"}"#.into())
            .unwrap();
        // Turned off before the write: nothing is kept.
        store.keep_redacted_content(room, event, &content, || false).await.unwrap();
        assert!(store.kept_redacted_contents(room, vec![event.to_owned()]).await.unwrap().is_empty());
        store.keep_redacted_content(room, event, &content, || true).await.unwrap();
        // A later redaction of the same event never replaces what was kept.
        let later = RawValue::from_string(r#"{"msgtype":"m.text","body":"later"}"#.into()).unwrap();
        store.keep_redacted_content(room, event, &later, || true).await.unwrap();

        let ids = vec![event.to_owned(), event_id!("$unknown").to_owned()];
        let kept = store.kept_redacted_contents(room, ids.clone()).await.unwrap();
        assert_eq!(kept.len(), 1);
        assert_eq!(kept[0].0, event);
        assert_eq!(kept[0].1.get(), content.get());
        assert!(store.kept_redacted_contents(other, ids.clone()).await.unwrap().is_empty());

        // Nothing readable reaches the database file.
        let stored: Vec<u8> = store
            .read()
            .await
            .unwrap()
            .query_row("SELECT content FROM bloat_kept_redactions", (), |row| row.get(0))
            .await
            .unwrap();
        assert!(!stored.windows(6).any(|window| window == b"secret"));

        // Removing the room's events removes what was kept for them.
        store.clear_all_events(Some(room)).await.unwrap();
        assert!(store.kept_redacted_contents(room, ids.clone()).await.unwrap().is_empty());

        store.keep_redacted_content(room, event, &content, || true).await.unwrap();
        store.forget_kept_redactions().await.unwrap();
        assert!(store.kept_redacted_contents(room, ids).await.unwrap().is_empty());
    }
}
