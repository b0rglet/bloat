-- Store exact per-chunk counts alongside the links used by the SDK's ordering
-- tracker. Opening one event used to read a row for every message in the room.
ALTER TABLE linked_chunks ADD COLUMN item_count INTEGER NOT NULL DEFAULT 0
    CHECK (item_count >= 0);
UPDATE linked_chunks SET item_count = (
    SELECT COUNT(*) FROM event_chunks
    WHERE event_chunks.linked_chunk_id = linked_chunks.linked_chunk_id
      AND event_chunks.chunk_id = linked_chunks.id
) WHERE type = 'E';

CREATE TRIGGER chunk_item_insert AFTER INSERT ON event_chunks BEGIN
    UPDATE linked_chunks SET item_count = item_count + 1
        WHERE linked_chunk_id = NEW.linked_chunk_id AND id = NEW.chunk_id AND type = 'E';
END;

CREATE TRIGGER chunk_item_delete AFTER DELETE ON event_chunks BEGIN
    UPDATE linked_chunks SET item_count = item_count - 1
        WHERE linked_chunk_id = OLD.linked_chunk_id AND id = OLD.chunk_id AND type = 'E';
END;

CREATE TRIGGER chunk_item_move AFTER UPDATE OF linked_chunk_id, chunk_id ON event_chunks
WHEN OLD.linked_chunk_id != NEW.linked_chunk_id OR OLD.chunk_id != NEW.chunk_id BEGIN
    UPDATE linked_chunks SET item_count = item_count - 1
        WHERE linked_chunk_id = OLD.linked_chunk_id AND id = OLD.chunk_id AND type = 'E';
    UPDATE linked_chunks SET item_count = item_count + 1
        WHERE linked_chunk_id = NEW.linked_chunk_id AND id = NEW.chunk_id AND type = 'E';
END;
