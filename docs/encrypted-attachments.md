# Encrypted attachments

Bloat can attach images, audio, video and files through the paperclip, a file
drop, or image/file paste. Up to four selections can be reviewed together. The selected filenames appear inside the composer. Type an optional caption
after them and use the usual Send shortcut or arrow button. A single file and
its caption share one Matrix event. When sending several files, the last file
carries the caption. If an upload fails, retry sends the remaining files.
Text paste keeps Flutter's text-editing behavior.

Ordinary macOS, Windows and Linux files use opaque native read handles. The platform
plugin retains the selected file's grant/descriptor and reads bounded chunks;
Dart receives no filesystem path. Leaving the composer closes selections that
have not been queued. The SDK checks a cached homeserver limit when queuing a
file. With no cached limit it can still queue the file offline and fetch the
limit when upload begins. Available local storage also limits staging.

Queued bytes live in the SDK's encrypted SQLite media store, in chunks of at
most 256 KiB. The SDK owns queue persistence, encrypted upload, local echoes,
retry and restart recovery. Enqueue takes ownership before its caller can be
cancelled; an uncertain storage failure must not delete possibly queued data.
On startup, abandoned protected staging is removed only after all primary and
dependent queue references have been read successfully. This adds no helper
process or wait to user-initiated quit.

Clipboard images keep their original pixel dimensions. PNG input is preserved;
other supported clipboard image formats can be converted losslessly to PNG.
Clipboard decoding and encoded-image buffers still have safety bounds, and
oversized clipboard images report an error rather than silently downsampling.
Windows virtual-file providers that require a buffered COM payload still have a
bounded import path; save a larger virtual attachment to disk and attach that
file instead.

Images appear inline by default in conversations and the media inspector.
Turn off **Settings → Appearance → Messages → Show inline images** to load
individual previews on demand. Click a preview to zoom or right-click for
**Copy image** and **Save image…**. Copy puts full-resolution pixels on the
clipboard (the first frame for animations). Save preserves the original file,
including animation. Both actions reuse the verified media already in the row.

Inline images use a bounded
resize/decode and reject unsafe encoded dimensions. Preview and embedded-player
bytes remain limited to 16 MiB; a larger or unsupported preview does not prevent
**Save…** from exporting the full file. Playback is offered only where the native
player supports it.

Downloads stay on the account's homeserver, negotiate supported Matrix media
endpoints, and reject redirects. The SDK decryptor verifies encrypted content
before a completed download becomes readable. Bounded network/decoder channels
feed encrypted staging; there is no plaintext attachment cache. Small existing
SDK cache entries and completed chunked cache entries remain usable offline.
Authenticated downloads retain the SDK token-refresh recovery path; this does
not delay quit.

**Save…** streams to an explicitly chosen destination, up to 4 GiB; a download
that declares more is refused before anything is staged. Native save
transactions stage the export on the destination volume and publish it
atomically after successful completion, except on a Linux filesystem with
neither no-replace renames nor hard links, where a new file's name is first
reserved with an empty placeholder (see the [Linux guide](linux-support.md)). macOS uses Foundation’s private item replacement
directory for the save-panel grant. Cancellation before final commit, or a failed transfer,
preserves an existing destination. Once final commit has been submitted, closing
the view does not undo the save.
Closing or replacing an attachment view cancels the native download, including
while it is preparing its first readable chunk. User-selected exports are
plaintext. The SDK encrypts its own staging and cache.

SDK cache retention is a cleanup target, not a hard limit on queued uploads.
Pinned unsent files survive cleanup, and retention accounts for encrypted chunk
storage. No external application opens automatically.

File selection and export use native services on macOS, Windows and Linux. Platform validation is recorded in [Windows support](windows-support.md) and [Linux support](linux-support.md).
