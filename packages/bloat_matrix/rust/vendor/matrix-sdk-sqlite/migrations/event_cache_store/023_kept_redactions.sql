-- Bloat: the content a message showed when it was redacted, kept only while
-- the user asks Bloat to show deleted messages. Keyed and encrypted like the
-- event itself, and removed with it.
CREATE TABLE bloat_kept_redactions (
    event_id BLOB PRIMARY KEY NOT NULL,
    room_id BLOB NOT NULL,
    content BLOB NOT NULL
) WITHOUT ROWID;
CREATE TRIGGER bloat_kept_redactions_event_deleted AFTER DELETE ON events BEGIN
    DELETE FROM bloat_kept_redactions WHERE event_id=OLD.event_id;
END;
