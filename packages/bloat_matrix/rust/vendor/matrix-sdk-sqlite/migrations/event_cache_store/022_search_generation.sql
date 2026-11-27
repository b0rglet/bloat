-- Bloat: independent acknowledgements for different on-disk search schemas.
-- Legacy releases write/consume local_search_outbox. Keep the opaque dirty key
-- in the v5 queue even when another version acknowledges it first. Both queues
-- coalesce by event, including updates to a relation's original event.
CREATE TABLE local_search_outbox_v5 (
    sequence INTEGER PRIMARY KEY AUTOINCREMENT,
    event_id BLOB NOT NULL UNIQUE,
    room_id BLOB NOT NULL
);
CREATE INDEX local_search_outbox_v5_room ON local_search_outbox_v5(room_id, sequence);
CREATE TRIGGER local_search_v5_insert AFTER INSERT ON local_search_outbox BEGIN
    INSERT INTO local_search_outbox_v5(event_id, room_id) VALUES (NEW.event_id, NEW.room_id)
        ON CONFLICT(event_id) DO UPDATE SET sequence=excluded.sequence, room_id=excluded.room_id;
END;
CREATE TRIGGER local_search_v5_update AFTER UPDATE ON local_search_outbox BEGIN
    INSERT INTO local_search_outbox_v5(event_id, room_id) VALUES (NEW.event_id, NEW.room_id)
        ON CONFLICT(event_id) DO UPDATE SET sequence=excluded.sequence, room_id=excluded.room_id;
END;
INSERT INTO local_search_outbox_v5(event_id, room_id) SELECT event_id, room_id FROM events;

-- Keep track of pending legacy deletions so retirement never scans all retained
-- history. Once no older index exists, these keys have no documents to remove.
CREATE TABLE local_search_legacy_tombstones (event_id BLOB PRIMARY KEY) WITHOUT ROWID;
INSERT INTO local_search_legacy_tombstones
    SELECT o.event_id FROM local_search_outbox o WHERE NOT EXISTS
    (SELECT 1 FROM events e WHERE e.event_id=o.event_id);
CREATE TRIGGER local_search_legacy_deleted AFTER DELETE ON events BEGIN
    INSERT OR IGNORE INTO local_search_legacy_tombstones VALUES (OLD.event_id);
END;
CREATE TRIGGER local_search_legacy_reinserted AFTER INSERT ON events BEGIN
    DELETE FROM local_search_legacy_tombstones WHERE event_id=NEW.event_id;
END;
CREATE TRIGGER local_search_legacy_ack AFTER DELETE ON local_search_outbox BEGIN
    DELETE FROM local_search_legacy_tombstones WHERE event_id=OLD.event_id;
END;
