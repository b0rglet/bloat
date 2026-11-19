-- Only opaque SDK-hashed keys are persisted here. Message content, IDs,
-- timestamps and search terms live in the authenticated encrypted index.
ALTER TABLE events ADD COLUMN search_digest BLOB;
CREATE TABLE local_search_outbox (
    sequence INTEGER PRIMARY KEY AUTOINCREMENT,
    event_id BLOB NOT NULL UNIQUE,
    room_id BLOB NOT NULL
);
CREATE INDEX local_search_outbox_room ON local_search_outbox(room_id, sequence);
CREATE TABLE local_search_revision (revision INTEGER NOT NULL);
INSERT INTO local_search_revision VALUES (0);
INSERT INTO local_search_outbox(event_id, room_id)
    SELECT event_id, room_id FROM events;
CREATE TRIGGER local_search_insert AFTER INSERT ON events BEGIN
    UPDATE local_search_revision SET revision=revision+1 WHERE NEW.rel_type='m.replace';
    INSERT INTO local_search_outbox(event_id, room_id) VALUES (NEW.event_id, NEW.room_id)
        ON CONFLICT(event_id) DO UPDATE SET sequence=excluded.sequence,room_id=excluded.room_id;
    INSERT INTO local_search_outbox(event_id, room_id)
        SELECT NEW.relates_to, NEW.room_id WHERE NEW.relates_to IS NOT NULL
        ON CONFLICT(event_id) DO UPDATE SET sequence=excluded.sequence,room_id=excluded.room_id;
END;
CREATE TRIGGER local_search_delete AFTER DELETE ON events BEGIN
    UPDATE local_search_revision SET revision=revision+1;
    INSERT INTO local_search_outbox(event_id, room_id) VALUES (OLD.event_id, OLD.room_id)
        ON CONFLICT(event_id) DO UPDATE SET sequence=excluded.sequence,room_id=excluded.room_id;
    INSERT INTO local_search_outbox(event_id, room_id)
        SELECT OLD.relates_to, OLD.room_id WHERE OLD.relates_to IS NOT NULL
        ON CONFLICT(event_id) DO UPDATE SET sequence=excluded.sequence,room_id=excluded.room_id;
END;
CREATE TRIGGER local_search_update AFTER UPDATE ON events
WHEN OLD.content IS NOT NEW.content OR OLD.room_id IS NOT NEW.room_id BEGIN
    UPDATE local_search_revision SET revision=revision+1
        WHERE OLD.search_digest IS NOT NEW.search_digest;
    INSERT INTO local_search_outbox(event_id, room_id) VALUES (NEW.event_id, NEW.room_id)
        ON CONFLICT(event_id) DO UPDATE SET sequence=excluded.sequence,room_id=excluded.room_id;
    INSERT INTO local_search_outbox(event_id, room_id)
        SELECT OLD.relates_to, OLD.room_id WHERE OLD.relates_to IS NOT NULL
        ON CONFLICT(event_id) DO UPDATE SET sequence=excluded.sequence,room_id=excluded.room_id;
    INSERT INTO local_search_outbox(event_id, room_id)
        SELECT NEW.relates_to, NEW.room_id WHERE NEW.relates_to IS NOT NULL
        ON CONFLICT(event_id) DO UPDATE SET sequence=excluded.sequence,room_id=excluded.room_id;
END;
