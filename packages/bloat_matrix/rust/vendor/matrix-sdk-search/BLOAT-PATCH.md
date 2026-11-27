# Encrypted directory access for the SDK event-store index

Snapshot: matrix-sdk-search 0.19.1 from the published Cargo registry package.
Original package SHA-256:
`2c19e7636e14fd01ce07856e3ed1bd116a00fa05661ea4b9b88f8970bb4b291d`.
Original copyright and Apache-2.0 license notices are retained.

The package reexports `EncryptedMmapDirectory`. The SDK's SQLite event cache
uses this authenticated encrypted directory for a
single account-wide Tantivy index. Its path is constant within the account
directory and never includes raw room IDs, including on Windows. Its encryption
password is a domain-separated high-entropy key derived by the SDK StoreCipher;
there is no unencrypted production index or plaintext temporary corpus.

The derived index uses a new authenticated block format: 64-KiB AES-CTR blocks
with HMAC-SHA256 binding the path, random file IV, block index, block length and
ciphertext. A separately authenticated footer binds the complete plaintext
length. Range reads authenticate before decrypting and use one block of scratch
space; opening a segment no longer decrypts the entire file into a byte vector.
There is no legacy-format fallback. The application rebuilds this disposable
index from the encrypted SDK event store under a new versioned directory.

Encrypted key creation and rewrapping use a synced atomic sibling replacement.
Index metadata publication explicitly finalizes authentication, propagates
write failures and syncs the containing directory. On Windows that sync does
nothing: Tantivy 0.26.2 leaves `sync_directory` empty there, on the grounds
that a directory entry needs no separate flush, so publication rests on the
atomic write alone. Terminating segment writes
also delegate the underlying durable file flush before SQLite acknowledges
indexed changes. Tests cover IV, path, order, length and ciphertext tampering,
bounded range reads of a large segment, and failed/interrupted key publication.
Directory diagnostics deliberately omit both encryption and authentication
keys; a regression covers ordinary and pretty Debug formatting.

The SDK event-store patch supplies resumable transaction-backed catch-up,
room/thread coverage, effective replacement resolution, and stable keyset
snapshots. The upstream experimental room-search lifecycle is not enabled.

`tool/sdk_patches.dart` verifies this package against the hash-checked published
archive plus the corresponding private patch. No repository publication is
implied by this maintenance note.

Authenticated metadata read failures preserve their corruption classification
through the directory interface. This lets the event store rebuild derived
data from source history while surfacing ordinary filesystem access errors.
