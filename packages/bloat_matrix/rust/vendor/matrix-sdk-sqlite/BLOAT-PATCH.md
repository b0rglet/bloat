# Private source-bound media cache patch

Snapshot: matrix-sdk-sqlite 0.19.1, published crates.io archive SHA-256
`8d4271e06d52a17bc6ec39b5a2985b65dcced737969fac3678967783656edb34`.
Original copyright and Apache-2.0 license are retained.

Bloat always opens SDK SQLite stores. Its remote media cache format key now
includes a versioned SHA-256 of the complete MediaSource, including encryption
key, IV, hash and version. Serialized source secrets are zeroized after hashing.
URI indexing is unchanged, so URI-wide deletion removes every source variant;
SDK retention, encryption, concurrent writes and upload-key replacement remain
owned by the SDK store. Plain and encrypted remote keys both change so legacy
plaintext entries with no source binding are never trusted as another source.
Existing remote downloads are refetched once. Local send-queue keys retain their
old representation to preserve unsent attachment bytes across upgrades.

The SDK memory store is not modified or used by Bloat production sessions.
Re-evaluate this patch when updating the pinned SDK. No external publication is
authorized. The verified archive plus matrix-sdk-sqlite.patch reconstructs this
directory; all files remain pinned native build inputs.
