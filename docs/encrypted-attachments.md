# Encrypted attachments

Bloat supports images and files (including downloadable audio/video files without playback controls) up to 16 MiB each, with up to four files staged
for review. Attach files through the paperclip, drop files onto the window, or
paste images/files with Command-V (Command-Shift-V also opens attachment paste).
Ordinary text paste keeps Flutter's text-editing behavior. Press **Send attachments**
to put the selection on the SDK's durable queue. Text drafts remain independent;
attachments are sent separately from replies/edits in this first version.

Staged selections are memory-only and are discarded when leaving that composer.
Once queued, the SDK owns encrypted uploads, local echoes, progress, retry/cancel
and process-restart recovery. Cancel/retry use the existing message action menu.
Attachment metadata crosses timeline snapshots; URLs, keys and payload bytes do
not. Queue/storage errors retain files that have not successfully been queued.

Images load on request and are limited to 16 megapixels, at most 8192 pixels on
either dimension, with a bounded inline decode. This avoids automatic downloads
while scrolling. Clipboard images are converted to PNG with a maximum 2048-pixel
edge. Unsupported/oversized previews fail without preventing an explicit file
save, provided the file itself fits the byte limit.

Downloads stay on the account's homeserver and negotiate the SDK's supported
media endpoints. Redirects are disabled. At most two network media downloads run
per account; declared lengths and streamed bytes are both limited. The Matrix
SDK decryptor verifies encrypted attachments. The account's existing Keychain
store secret encrypts the SQLite media cache, including cached upload bytes and
downloaded plaintext. Cache retention is configured for 256 MiB and hourly
cleanup; SDK-pinned unsent uploads are retained even if cache limits are exceeded.
Retention is a cleanup target, not a hard cap on total disk use or queued uploads.

An authenticated download rejected with `M_UNKNOWN_TOKEN` asks the SDK to refresh
the session and retries once with its current token. Concurrent downloads share
successful recovery; token rotation and session-change persistence remain owned
by the SDK. Authentication error bodies have an 8 KiB limit, and the retry keeps
the same redirect and 16 MiB download limits. A missing/rejected refresh token
reports an expired session; temporary refresh failures remain retryable. This
recovery adds no wait to process quit.

The macOS adapter reads files while their security-scoped grant is held. It
rejects directories and over-limit reads, creates no staging files, and releases
the grant afterward. Plaintext is written only by **Save…** to the user-selected
NSSavePanel destination. Bloat does not make persistent plaintext temporary files
for previews or open attachments in external applications automatically.

The new native UI adapter is macOS-specific. Linux/Windows file dialogs,
clipboard images, drag/drop and export remain platform work; see the
[desktop package assessment](desktop-services-assessment.md).

Validation includes encrypted peer round-trip, at-rest payload checks, offline
SIGKILL/reopen, in-flight progress/cancel, retry, tampered ciphertext and declared/chunked oversized
downloads. The macOS desktop integration additionally exercises actual FFI
payloads larger than the ordinary snapshot collection limit and bounded previews.
Chooser/drop visual behavior still benefits from a manual pass on physical
hardware, alongside the notification checklist.
