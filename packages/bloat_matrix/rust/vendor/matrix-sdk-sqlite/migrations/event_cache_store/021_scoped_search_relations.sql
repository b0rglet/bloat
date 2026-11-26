-- Rebuild only documents which an earlier cross-room relation could have evicted.
INSERT INTO local_search_outbox(event_id, room_id)
    SELECT target.event_id, target.room_id FROM events AS target
    WHERE EXISTS (SELECT 1 FROM events AS relation
                  WHERE relation.relates_to=target.event_id AND relation.room_id<>target.room_id)
    ON CONFLICT(event_id) DO UPDATE SET sequence=excluded.sequence, room_id=excluded.room_id;
DROP TRIGGER local_search_insert;
DROP TRIGGER local_search_update;
DROP TRIGGER local_search_delete;
CREATE TRIGGER local_search_insert AFTER INSERT ON events BEGIN
    UPDATE local_search_revision SET revision=revision+1 WHERE NEW.rel_type='m.replace';
    INSERT INTO local_search_outbox(event_id, room_id) VALUES (NEW.event_id, NEW.room_id)
        ON CONFLICT(event_id) DO UPDATE SET sequence=excluded.sequence,room_id=excluded.room_id;
    INSERT INTO local_search_outbox(event_id, room_id)
        SELECT event_id, room_id FROM events WHERE event_id=NEW.relates_to AND room_id=NEW.room_id
        ON CONFLICT(event_id) DO UPDATE SET sequence=excluded.sequence,room_id=excluded.room_id;
END;
CREATE TRIGGER local_search_delete AFTER DELETE ON events BEGIN
    UPDATE local_search_revision SET revision=revision+1;
    INSERT INTO local_search_outbox(event_id, room_id) VALUES (OLD.event_id, OLD.room_id)
        ON CONFLICT(event_id) DO UPDATE SET sequence=excluded.sequence,room_id=excluded.room_id;
    INSERT INTO local_search_outbox(event_id, room_id)
        SELECT event_id, room_id FROM events WHERE event_id=OLD.relates_to AND room_id=OLD.room_id
        ON CONFLICT(event_id) DO UPDATE SET sequence=excluded.sequence,room_id=excluded.room_id;
END;
CREATE TRIGGER local_search_update AFTER UPDATE ON events
WHEN OLD.content IS NOT NEW.content OR OLD.room_id IS NOT NEW.room_id BEGIN
    UPDATE local_search_revision SET revision=revision+1
        WHERE OLD.search_digest IS NOT NEW.search_digest;
    INSERT INTO local_search_outbox(event_id, room_id) VALUES (NEW.event_id, NEW.room_id)
        ON CONFLICT(event_id) DO UPDATE SET sequence=excluded.sequence,room_id=excluded.room_id;
    INSERT INTO local_search_outbox(event_id, room_id)
        SELECT event_id, room_id FROM events WHERE event_id=OLD.relates_to AND room_id=OLD.room_id
        ON CONFLICT(event_id) DO UPDATE SET sequence=excluded.sequence,room_id=excluded.room_id;
    INSERT INTO local_search_outbox(event_id, room_id)
        SELECT event_id, room_id FROM events WHERE event_id=NEW.relates_to AND room_id=NEW.room_id
        ON CONFLICT(event_id) DO UPDATE SET sequence=excluded.sequence,room_id=excluded.room_id;
END;
