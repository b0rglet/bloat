-- Bloat: encrypted streaming attachments remain owned by the SDK media store.
-- The media parent keeps the existing retention, removal and rename policy.
CREATE TABLE media_chunked (
    uri BLOB NOT NULL,
    format BLOB NOT NULL,
    expected_size INTEGER,
    written_size INTEGER NOT NULL DEFAULT 0 CHECK (written_size >= 0),
    stored_size INTEGER NOT NULL DEFAULT 0 CHECK (stored_size >= 0),
    complete BOOLEAN NOT NULL DEFAULT FALSE,
    claimed BOOLEAN NOT NULL DEFAULT FALSE,
    PRIMARY KEY (uri, format),
    FOREIGN KEY (uri, format) REFERENCES media(uri, format)
        ON DELETE CASCADE ON UPDATE CASCADE
);

CREATE TABLE media_chunks (
    uri BLOB NOT NULL,
    format BLOB NOT NULL,
    offset INTEGER NOT NULL CHECK (offset >= 0),
    size INTEGER NOT NULL CHECK (size > 0 AND size <= 262144),
    data BLOB NOT NULL,
    PRIMARY KEY (uri, format, offset),
    FOREIGN KEY (uri, format) REFERENCES media_chunked(uri, format)
        ON DELETE CASCADE ON UPDATE CASCADE
);
