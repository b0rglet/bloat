# Linux implementation and acceptance

Linux has a GTK runner and native notification/focus services. It is still a
port in progress: protocol tests and an isolated Debian ARM64 X11 run do not
establish GNOME/KDE, Wayland or full account-lifecycle acceptance. Use the pinned
Flutter SDK and the [source-only Matrix build workflow](native-ffi.md); a missing native
hash is a build failure, never permission to use an unverified library.

## Implemented boundaries

| Component | Implementation |
| --- | --- |
| Notifications | `desktop_services/linux`: asynchronous GIO calls to the session's freedesktop notification service; actual daemon capabilities determine availability. |
| Focus and window actions | The same plugin observes the primary GTK window. Focus/read exposure does not depend on notification permission. |
| Delivery and click admission | `desktop_services/common/notification_gate.*`, shared with Windows. Matrix/account/read/mute/preview decisions stay in Bloat. |
| Process ownership | The runner uses unique `GtkApplication` activation plus a private per-user file lease, acquired before engine/account startup. A different session bus cannot bypass the lease. The window maps on Flutter's first frame, or after 10 seconds without one, so a renderer that never draws cannot hide the lease holder. |
| Quit | Native close and Ctrl+Q hide the window and arm a separate 200 ms watchdog. Checked Dart saves may finish sooner; the deadline terminates the entire process even if the GTK thread stalls or Dart never answers. Explicit activation can cancel a pending quit until final cleanup commits. If a named export needs cleanup, the runner reserves the last 50 ms for it. SIGTERM, SIGINT and SIGHUP (a plain `kill`, a closed terminal, or a desktop or systemd stopping the session's processes) take the same checked quit instead of ending the process at once; a signal that Bloat was started with ignored, as `nohup` ignores SIGHUP and a shell ignores SIGINT for a background job, stays ignored. The runner registers with the GNOME session manager: before logout or shutdown it holds the session end while the checked quit runs, and a session end that skips that question (a forced logout) still takes the checked quit from GTK's shutdown, within the same deadline, unless the desktop closes the display first. The pinned Flutter Linux embedder runs Dart on the GTK thread on Linux, so an isolate that blocks its thread also blocks the close request itself, and a termination signal waits for that thread just as a close does; the desktop's not-responding prompt then offers to force quit, and SIGKILL still ends the process. |
| App notification defaults | The runner writes five boolean preferences atomically with private permissions. These are not credentials or notification routing records. |
| Files | `desktop_services/linux/linux_files.*`: GTK file chooser, clipboard files and images, drops on the Flutter view, chunked reads from descriptors opened at selection and atomic exports; see [Files, clipboard and drops](#files-clipboard-and-drops). |
| Settings and About | Panels inside the main window; Linux Bloat has one window. See [Settings and About](#settings-and-about). |
| Browser sign-in | `desktop_services/linux/linux_browser.*`: default browser, callback through the installed desktop entry's `dev.slopbot.bloat:` scheme and GApplication `open`; see [Browser sign-in](#browser-sign-in). |
| Secrets | `desktop_services/linux/secret_store.*`: Bloat's records in one Secret Service item per application, in the `ProtectedStore` format shared with Windows. Libsecret calls, including keyring unlock prompts, run on one storage thread, so a locked keyring never stalls the GTK main loop or quit. The first request imports the records left by `flutter_secure_storage` once, with a receipt naming every legacy item it found, then removes them. A cleanup interrupted by a failure or crash finishes on a later open. A different legacy item, written later by an older build, is preserved but never imported, and the committed store stays usable. An unreadable first import preserves the original records. There is no plaintext fallback. |

The app policy directory is `$XDG_DATA_HOME/dev.slopbot.bloat` (normally
`~/.local/share/dev.slopbot.bloat`). `instance.lock` is held for the process
lifetime; `notifications.ini` contains only the five notification toggles.
Malformed or unsafe existing files are preserved and reported as errors.
A refused start (the lease held by another desktop session, or a data
directory with any group or other permission bits or another owner, for
example after a restore with default modes) prints its reason on stderr and,
when a display is available, also shows it in an error dialog, since a desktop
launcher shows no terminal; Bloat then exits with status 1.
Account credentials and encrypted Matrix stores retain their separate owners.

## Notification behavior

The plugin implements the
[freedesktop Desktop Notifications protocol](https://specifications.freedesktop.org/notification/latest-single/).
It uses the desktop's session bus and supports normal service activation when a
daemon starts on demand. When no daemon owns the name (a lazily launched
daemon such as dunst or mako that has exited or idled out), the next request
asks the bus to start it (`StartServiceByName`, bounded like other calls) and
continues with the new daemon. After a failed start, a later request can retry
once a one-second cooldown expires. An owner change clears the cooldown immediately. It handles daemon replacement, delayed replies, failed
withdrawal/retry, account revocation, replacement cards and per-conversation focus
suppression. A title or body over 8192 UTF-8 bytes, such as a long room or
display name, is shortened at a character boundary with an ellipsis rather than
refused; one over 1 MiB is invalid input. Text is escaped when the server
accepts markup. A card that may
play a sound names `message-new-instant` from the sound theme
(`sound-name`), which GNOME Shell requires before it plays anything; other
cards set `suppress-sound`. Opaque routing
identities remain in bounded process memory and are not included in OS hints.

The physical notification limit is defined by
[`LinuxNotifications::kPhysicalLimit`](../packages/desktop_services/linux/notifications.h).
It leaves room below the session bus's usual pending-reply limit for cleanup and
other services. Backpressure does not consume a deduplication marker. Window and
notification channel requests are separately bounded, with disposal admitted
even when the ordinary request queue is full.

Click actions require the running client. Linux does not claim cold notification
launch. An admitted fresh click reveals the native window before Dart routes
the account and conversation; duplicate clicks and queued-action wakeups do not
reveal it again. Cards request transient presentation; Bloat begins withdrawing them on
quit, and native disposal also attempts withdrawal. A forced exit can beat the
daemon, and the protocol cannot withdraw a card whose server never returns its
ID. Neither cleanup nor an unavailable daemon may extend the user-quit deadline.

[`test_linux_app_notifications.dart`](../tool/test_linux_app_notifications.dart)
checks this with the whole application. A disposable Tuwunel server and trusted
peers send encrypted messages to the real app on an isolated X11 display with
Openbox, in a private session with a disposable keyring. The bus starts a
recording notification server
([`notification_daemon_fixture.cpp`](../packages/desktop_services/linux/test/notification_daemon_fixture.cpp))
on demand, as a desktop starts dunst or mako, and the test reads exactly what
Bloat sent it. It covers private cards, the named sound, one card per
conversation, a quiet room, a click that reveals the minimized window in the
other conversation, withdrawal on read, preview opt-in and opt-out, a server
that exits and is started again, and sign-out. Build the fixture first:

```sh
dart tool/test_linux_native.dart --nix
dart tool/test_linux_app_notifications.dart
```

Unread counts use the Unity launcher-entry signal (`com.canonical.Unity.LauncherEntry`)
for the installed `dev.slopbot.bloat.desktop` entry. Ubuntu Dock (Dash to Dock),
KDE Plasma and Plank show it; docks drop it when Bloat's bus connection closes,
and desktops without such a dock ignore it. The count stays hidden while the
badge preference is off and resets when the account binding changes. Bloat
treats the badge as an optional decoration.

**Open notification settings** launches the current desktop's own settings
entry, chosen from `XDG_CURRENT_DESKTOP` (GNOME/Unity, Budgie, KDE, Xfce,
Cinnamon, MATE or LXQt) and only if it is installed; other desktops get
`unsupported` rather than a guess. Bloat offers it while notifications are on,
because the desktop owns banners, the lock screen and Do Not Disturb. A missing
notification daemon is described as unavailable, not as a denied permission, and
desktop settings are not offered for it.

## Files, clipboard and drops

`desktop_services/linux/linux_files.*` implements the same file service as
Windows. Dialogs, pastes and drops run one at a time, in order; source reads
and export writes run one at a time in their own order, so a dialog left open
does not pause an upload or a streamed save. File I/O runs on GLib worker
threads and replies on the GTK thread.

- **Attach** opens GTK's native file chooser (the desktop portal when GTK uses
  one) for up to four files. Each chosen file is opened once, at selection;
  Dart then reads that descriptor in 256 KiB chunks, so renaming or replacing
  the path afterwards cannot change what is sent. Folders, empty files, FIFOs
  and other special files are refused before any read. At most 64 selected
  files may be open at once.
- **Paste** takes files from `text/uri-list` or `x-special/gnome-copied-files`,
  then images: `image/png` as is, any other GdkPixbuf format converted to PNG
  (`clipboard.png`). Only these image entries are marked `clipboardImage`, so
  the composer can tell copied image data from a copied file. With neither,
  the composer pastes text as usual, and so it
  does for a URI list of only web links (`http`, `https`, `mailto`, `matrix`),
  as a browser's Copy Link offers. For those links, the composer prefers the offered
  text and otherwise inserts the URI list, one link per line. Scheme matching ignores case. Only local files can be attached: a file URI
  with an authority must name `localhost` or this computer's host name, and
  other schemes, such as `sftp`, are refused.
- **Drops** accept `text/uri-list` on the Flutter view only while Bloat has set
  a drop destination; a drop whose destination changed while its files were
  opened is discarded.
- **Save** and streamed exports use a native save dialog with overwrite
  confirmation and write to an unnamed `O_TMPFILE` file in the destination's
  folder. On commit it is flushed with `fsync`, then linked into place, or, when
  overwriting, linked under a temporary name and renamed over the destination.
  A quit or crash before the commit therefore leaves no partial file. On
  filesystems without `O_TMPFILE` (such as FAT, exFAT and NFS) the staging file
  is a hidden file created with `O_EXCL` beside the destination; cancelling,
  failure and engine disposal remove it. On quit, cleanup runs within the 200 ms
  deadline. A stalled filesystem or abrupt process death can leave the hidden
  staging file behind. The original destination stays intact. Overwriting
  preserves the destination’s owner, group, permission bits and POSIX access
  ACL. If these cannot be preserved, the save fails. A file created after the
  dialog is never replaced: a new file is published with a no-replace rename
  or a hard link, and on filesystems with neither (some FUSE and 9p mounts) by
  reserving the name with an empty placeholder created with `O_EXCL` and
  renaming the staged file over it. There, other programs can see the empty
  placeholder until the rename, a crash in between can leave it behind, and a
  file that another program puts in its place in the moment between the final
  check and the rename would be replaced. Links and hard-linked destinations
  are refused.

Inline images use the same native save as other attachments.

## Settings and About

Settings and About open as panels inside the main window, as on Windows.
Linux Bloat has one window: separate Settings and About windows, as on macOS,
were implemented with Flutter's experimental windowing and then removed because
destroying a closed window's view crashes on X11 in Flutter 3.50.1. Before
adding windows again, read [Linux multi-window status](linux-multi-window.md)
for the crash, the workarounds that were needed and the checks to rerun.

## Browser sign-in

`desktop_services/linux/linux_browser.*` opens the authorization URL with the
desktop's default browser (`g_app_info_launch_default_for_uri_async`, through
the portal when sandboxed). Only `https`, or `http` to a loopback host, is
opened. The provider redirects to `dev.slopbot.bloat:/auth/callback`, and the
installed desktop entry handles that scheme in either of two ways:

- **D-Bus activation.** GIO-based launchers and browsers (GNOME, Firefox,
  `gio open`) call the running application's
  `org.freedesktop.Application.Open`. For a cold launch the installed D-Bus
  service starts Bloat with an empty argument list.
- **`Exec`.** Launchers that run the entry's command (generic `xdg-open` on
  Openbox, i3 or sway, KDE, and Chromium-family browsers through them) start a
  second Bloat process with the URI. The runner clears it from the command
  line other processes can read (`/proc/<pid>/cmdline`), forwards it to the
  running instance over the session bus and exits; it is never a Dart
  argument. With no running instance, Bloat starts without it.

GIO may rewrite the URI on the way: with GVfs, as on GNOME,
`dev.slopbot.bloat:/auth/callback?…` arrives as
`dev.slopbot.bloat:///auth/callback?…`. The URI's scheme, host and path must
match a pending sign-in; the plugin then returns the registered callback with
the received query, so the SDK's exact route check passes. The SDK checks
state and PKCE. A callback arriving with no pending request is ignored.
Cancel, quit and engine disposal settle the request as cancelled.

Browser sign-in needs that desktop entry to be the handler for the scheme, so
the login screen offers it only when the plugin reports the capability.
Otherwise it offers password sign-in and says that browser sign-in becomes
available once Bloat is installed for this desktop. GLib resolves a private
scheme from `mimeapps.list` or an indexed desktop database, so an installer
must run `update-desktop-database` or set the default handler.

[`test_linux_browser.dart`](../tool/test_linux_browser.dart) checks the whole
path with a real Matrix OAuth issuer (Tuwunel with MAS upstream identity), a
private desktop that maps http/https to a scripted browser and the callback
scheme to a desktop entry for the test build, and a private keyring session.
The first attempt is cancelled while the browser is "closed"; the second
completes the provider's real login form, opens the callback, and must end
signed in with the account restorable from the disposable keyring. Options
select how the callback travels: `--opener gio` (like Firefox) or
`--opener xdg-open` (like Chromium-family browsers), `--desktop generic`
(xdg-open runs `Exec`, as on Openbox) and `--gvfs` (a private GVfs daemon, as
on GNOME):

```sh
dart tool/test_linux_browser.dart --gvfs --opener xdg-open
# On an X11 display with Openbox:
dart tool/test_linux_browser.dart --desktop generic --opener xdg-open
```

## Installation and packaging

The release bundle (`flutter build linux --release`) carries its desktop entry,
AppStream metadata (`share/metainfo/dev.slopbot.bloat.metainfo.xml`) and icons
at 16–512 px. A bundle run in place uses its own icon for the window when the
icon theme has none.

[`package_linux.dart`](../tool/package_linux.dart) audits a release bundle
like the Windows packager: no links or development artifacts (such as a debug
`kernel_blob.bin`), every ELF image for the chosen CPU, the Matrix library
identical to `dnix.lock`, no fixture entry point in the AOT snapshot, the
desktop entry routing browser sign-in, every icon size, and bundled license
assets matching the checkout. It then writes a reproducible
`bloat-linux-<arch>.tar.gz`, with `SHA256SUMS`, an installation receipt and an
audit manifest:

```sh
dart tool/package_linux.dart --bundle apps/bloat/build/linux/x64/release/bundle \
  --arch x86_64 --output /path/to/new/directory
```

The archive's [`install.sh`](../tool/linux/install.sh) installs for the current
user, by default under `~/.local` (`--prefix DIR` chooses another): the
application in `lib/dev.slopbot.bloat`, a `bin/bloat` link, and the desktop
entry, icons and metadata under `share`. It compares the complete source and
staged payloads against `SHA256SUMS`, rejects links and special files, and
holds the application lease through installation. A failed upgrade restores
the previous application and desktop files.
The installer writes the absolute executable path into the desktop entry's
`Exec` and `TryExec` and into the D-Bus service file, refreshes the desktop
database and makes Bloat the handler of
`x-scheme-handler/dev.slopbot.bloat` (with `gio mime` or `xdg-mime`) so browser
sign-in returns to it. It then asks the session bus to reload its configuration
(`ReloadConfig` through `gdbus`, `busctl` or `dbus-send`), because dbus-broker
does not see a `dbus-1/services` directory created after it started, and
GNOME's launcher would otherwise fail to start Bloat until the next login. This
is best effort and is skipped when there is no session bus. [`uninstall.sh`](../tool/linux/uninstall.sh) removes
exactly those files and that one association. Neither touches saved accounts,
encrypted data or the keyring. `tool/test_linux_package.dart` covers the audit,
the archive and both scripts in a temporary home, including a modified package
and a running instance.

## Local checks

```sh
dart tool/test_linux_native.dart --nix --report .tools/linux-native-reports
```

This uses the repository-pinned GIO/GTK/D-Bus/CMake environment, starts isolated
test session buses, and exercises the production notification backend, the
shared delivery gate, the Secret Service record store and the runner's
storage/lease/deadline code, its termination-signal routing and its startup
refusals. Storage tests run a disposable
`gnome-keyring-daemon` on a private bus without service activation, including
the legacy import and a locked keyring. It never posts to the user's
notification daemon or reaches the user's keyring. On macOS the notification
protocol, file operations, storage worker and runner policy tests run as native
processes. The freedesktop launcher, browser, plugin channel integration,
POSIX ACL and real keyring cases run on Linux.

When the installed Flutter checkout contains engine sources, the wrapper also
compiles the production plugin with Flutter's real channel/codec sources and a
test messenger. It covers wire validation, event subscriptions, engine ownership,
missing host metadata, missing services and cancellation/disposal under load.
File requests are validated before their payloads reach the file service
(attachment bytes are outside the notification request budget), and dialogs
report `notReady` without a display. Malformed or oversized requests to other
operations retain the channel's input checks.
Storage requests are validated on the main thread and answered from the
storage thread; disposal settles any that are still pending.
No actual GTK window or Flutter engine is claimed by that null-view harness.
Select another pinned source checkout explicitly when needed:

```sh
dart tool/test_linux_native.dart --nix --flutter-source /path/to/flutter
```

On a Linux desktop, the resulting channel-test binary also has an explicit GTK
window regression. Run `plugin_channel_test --window-activation` under a test
display (for example `xvfb-run -a .../plugin_channel_test --window-activation`).
It uses a private notification daemon and tests real GTK reveal on a fresh
click, quiet duplicate/replayed actions and revoked-account rejection. It also
pastes a link-only GTK clipboard through the channel: a request with
`includeText` receives the links as text, and an ordinary paste receives no
files. A pasted PNG is marked `clipboardImage` and a copied file is not. It fails
if no display is available; the ordinary headless suite does not claim this
extra check.

Likewise `linux_files_test --desktop` (for example
`xvfb-run -a .../linux_files_test --desktop`, with `xdotool` installed) pastes
real GTK clipboard files and images and performs a real X11 drag and drop onto
a drop target, and checks that only clipboard image data is marked as such.
The headless `linux_files_test` covers selection sources, limits, atomic and
streamed saves (including, through a test hook, a filesystem with neither
no-replace renames nor hard links), ordering, reads and export writes while a
dialog is left open, disposal and drop destinations with scripted dialog
selections.

The real application's GTK dialogs, clipboard and exports are exercised by
[`linux_file_dialogs_test.dart`](../apps/bloat/integration_test/linux_file_dialogs_test.dart).
It types paths into dialogs it opens, so run it only on a disposable X11
display with a window manager and `xdotool`, in a private session:

```sh
cd apps/bloat
BLOAT_LINUX_FILE_DIALOGS=1 dart ../../tool/linux_private_session.dart --no-keyring -- \
  flutter test integration_test/linux_file_dialogs_test.dart -d linux
```

Run app-level Secret Service checks with
[`linux_private_session.dart`](../tool/linux_private_session.dart). It runs a
command on a private session bus with a disposable gnome-keyring (unlocked, or
locked with `--locked`) and temporary `XDG_DATA_HOME`/`XDG_RUNTIME_DIR`, so it
never reaches the user's keyring or app data. `--locked` fails before running
the command unless the Secret Service `Lock` call locked the login collection
without asking for a prompt and the collection's `Locked` property then reads
true. The bus has no service directories; `--prompter` allows activating only
the desktop's keyring prompter. The display stays reachable.

```sh
cd apps/bloat
dart ../../tool/linux_private_session.dart -- \
  flutter test integration_test/bridge_smoke_test.dart -d linux
BLOAT_LOCKED_KEYRING=1 dart ../../tool/linux_private_session.dart --locked --prompter -- \
  flutter test integration_test/linux_locked_keyring_test.dart -d linux
```

The second command leaves a real unlock prompt unanswered and requires other
desktop calls to complete meanwhile. It also requires the vault read to still
be waiting 5 s after those calls return: on an unlocked collection the read
returns at once, and without `--prompter` no prompt can be shown and the read
fails, so either case fails the test instead of passing without a pending
prompt. With
the earlier synchronous storage plugin, the GTK main loop waited for the prompt
and the test never finished.

`bash tool/test_matrix.sh desktop` runs the real application against a
disposable Tuwunel server and trusted peer clients in the same kind of private
session: encrypted chat, threads, restoring the session from the Secret
Service vault, the restored workspace, reconnect and room workflows (signing out
during cleanup), then the bridge smoke test. It shows Bloat on the current
display. It does not cover the user's own keyring, locked-keyring recovery,
notifications or several accounts in one application.

Without `--nix`, install a C++20 compiler, CMake, Ninja, pkg-config, GLib/GIO,
GTK3 and libsecret development headers, `setfacl`, `dbus-daemon` and
`gnome-keyring-daemon`. The test command fails if its required
dependencies are unavailable. `bash tool/check.sh --headless` includes these
suites on macOS/Linux as well as the existing Dart, Rust and other native checks.

For a software-only display, set `FLUTTER_LINUX_RENDERER=software`. The runner
selects Skia text rendering to match that surface, including in release builds.

## First-frame window regression

[`linux_window_probe.dart`](../apps/bloat/lib/dev/linux_window_probe.dart) holds
Flutter's first frame while it launches a second copy of the actual GTK runner.
An acknowledged D-Bus activation checks that the original process keeps the same
owned X windows hidden. After frame release, exactly one original window must
map and survive minimize/restore. The `withdrawn` mode renders while hidden,
then checks the existing reopen/finish exchange. It exercises unarmed quit
presentation, not the 200 ms user-quit watchdog race. The `noframe` mode never
releases the first frame: the runner must reveal the same window after its
10-second fallback, so a GPU or driver that never draws cannot leave a hidden
process holding the instance lease. The `stalledquit` mode shows the window,
prints `BLOAT_LINUX_WINDOWS_STALLED <window>` and never completes Flutter's
app-exit request, like a quit waiting on a save or network request that does
not finish. It does not judge itself: a harness sends Ctrl+Q or the window
manager's close to that window and requires the process to exit shortly after
the 200 ms deadline.

Build its Flutter-only assets in a temporary package outside this Pub workspace
with the pinned SDK. This avoids loading Matrix or any account code:

```sh
bloat_source=$(pwd)
window_fixture=$(mktemp -d)
mkdir "$window_fixture/lib"
cp apps/bloat/lib/dev/linux_window_probe.dart "$window_fixture/lib/main.dart"
cat > "$window_fixture/pubspec.yaml" <<'EOF'
name: bloat_linux_window_fixture
publish_to: none
environment:
  sdk: ^3.14.0
dependencies:
  flutter:
    sdk: flutter
EOF
(cd "$window_fixture" && FLUTTER_LINUX=true flutter pub get --offline)
(cd "$window_fixture" && FLUTTER_LINUX=true flutter build bundle --debug \
  --no-pub --target-platform linux-arm64 -t lib/main.dart --asset-dir "$window_fixture/assets")
```

On Linux, supply the matching CPU's **debug engine from the same pinned Flutter
revision**, its `flutter_linux` headers and `icudtl.dat`. Run `flutter pub get`
in `apps/bloat` first: the fixture builds every plugin named in the generated
`generated_plugins.cmake` from the links that command creates under
`apps/bloat/linux/flutter/ephemeral/.plugin_symlinks`, at the locked versions.
The real runner registers those plugins; the probe calls none of them.
Use `linux-x64` instead of `linux-arm64` when appropriate. The
[CMake fixture](../apps/bloat/linux/runner/test/window_fixture/CMakeLists.txt)
builds the current runner, generated registrant and native plugins directly:

```sh
cmake -S "$bloat_source/apps/bloat/linux/runner/test/window_fixture" \
  -B "$window_fixture/native" -G Ninja -DCMAKE_BUILD_TYPE=Debug \
  -DFLUTTER_ENGINE=/path/to/matching/linux-debug-engine \
  -DFLUTTER_ASSETS="$window_fixture/assets"
cmake --build "$window_fixture/native" --parallel 1
```

For a separate build host, copy the assets and preserve the source layout for
`apps/bloat/linux/runner`, the generated files under `apps/bloat/linux/flutter`
with the plugin sources its links name, and
`packages/desktop_services/{linux,common,windows}` (the Linux plugin compiles
the shared protected-store sources from `windows`).
Set the paths above on the Linux machine. The fixture downloads nothing and
needs the usual GTK3/GIO/libsecret development packages and a C++20 compiler.

Run under a disposable X11 display and window manager, such as Xvfb/Openbox,
with `gdbus`, `xdotool`, `dbus-run-session` and `timeout` installed. Each mode
uses private storage directories and a private bus. Retain the whole-process
timeout: it also covers engine startup and native exit outside the probe's
bounded, explicitly terminated child processes. Set `probe_display` explicitly
to that disposable display before running. The software-renderer settings below
are those used for the isolated Xvfb check, not a rendering-performance test.

```sh
(
  set -eu
  : "${probe_display:?Set probe_display to the disposable X11 display}"
  for mode in normal withdrawn noframe; do
    probe_state=$(mktemp -d "$window_fixture/state-$mode-XXXXXX")
    mkdir -m 700 "$probe_state/data" "$probe_state/config" \
      "$probe_state/cache" "$probe_state/runtime"
    env GDK_BACKEND=x11 DISPLAY="$probe_display" \
      XDG_DATA_HOME="$probe_state/data" XDG_CONFIG_HOME="$probe_state/config" \
      XDG_CACHE_HOME="$probe_state/cache" XDG_RUNTIME_DIR="$probe_state/runtime" \
      FLUTTER_LINUX_RENDERER=software FLUTTER_ENGINE_SWITCHES=1 \
      FLUTTER_ENGINE_SWITCH_1=enable-impeller=false \
      BLOAT_LINUX_WINDOW_PROBE_MODE="$mode" \
      dbus-run-session -- timeout --kill-after=5s 120s "$window_fixture/native/bundle/bloat"
  done
)
```

Require exit zero and `BLOAT_LINUX_WINDOWS_RESULT` with `passed: true` for every
mode. Preserve failure output; a failed fixture precondition is not regression
evidence. Remove the owned temporary package/state directories afterward. This
does not establish Wayland, notification-daemon, account or release-packaging
acceptance, and emulated execution times are not hardware quit measurements.

## Recorded validation

On 2026-11-21 the security fixes were exercised on Ubuntu 24.04 ARM64 in a
local QEMU VM. All seven native desktop-service tests, the runner policy test
and all nine package tests passed. These covered Secret Service migration with
leftover records, exact POSIX ACL preservation, refusing remote file URIs and
restoring the app and desktop entries after a failed upgrade. Xvfb checks
exercised the GTK clipboard, drag and drop, and notification window activation.
A cold D-Bus activation check delivered a synthetic sign-in callback to a
receiver started without URI arguments. The ARM64 release runner and plugins
were compiled in the guest and exercised with the release Flutter AOT snapshot
and locked Matrix library. The app passed the Settings close, reuse, reopen
and quit checks on an isolated Xvfb display. Installing that audited bundle
and dispatching a synthetic redirect started the real Bloat process with only
the executable name in its argument vector. With an unlocked disposable
keyring, the installed app quit normally and the uninstaller removed its
executable and D-Bus service.

The [2026-11-22 x86_64 record](benchmarks/linux-desktop-x86_64-20261122.json)
covers browser sign-in on GNOME (GVfs) and Openbox-style desktops, the real
application's notifications against a recording server started by D-Bus
activation, per-window file dialogs, Settings under GNOME's Mutter, the
secondary-view destroy recheck on Flutter 3.50.1 and an installed package that
receives callbacks through D-Bus activation and Exec. Linux returned to a single
window after these records; their Settings window and per-window dialog results
describe the removed implementation (see
[Linux multi-window status](linux-multi-window.md)).

The [2026-11-21 x86_64 record](benchmarks/linux-desktop-x86_64-20261121.json)
covers the earlier Linux implementation on an Ubuntu 24.04 VM: the headless check,
the real application's file dialogs, browser sign-in against a real OAuth
issuer, Settings windows, the first-frame and stalled-quit fixtures, competing
session buses, crash recovery and an installed package. Runtime checks used
Xvfb/Openbox with private session buses and disposable keyrings; its limits
list what a person or another desktop must still check.

The [2026-11-10 Darwin protocol record](benchmarks/linux-services-darwin-arm64-20261110.json)
records the native channel, notification, lease and quit-policy checks and
source fingerprints from that Mac run.

The [2026-11-08 ARM64 record](benchmarks/linux-desktop-arm64-20261108.json)
covers real GTK windows, notification clicks, Secret Service and two disposable
Matrix accounts exchanging encrypted messages before and after restoring their
devices and stores. It records source hashes, sanitizer coverage, emulation
limits and the distinction between a runner fixture and release packaging.
Its disposable guest has been removed.

## Remaining desktop acceptance

Before distributing a Linux build, record results on the intended desktop and
CPU, using disposable accounts and an isolated credential namespace:

- Build and launch the full Flutter bundle, checking the embedded Matrix hash.
- Exercise a real Secret Service with locked/unlocked storage, relaunch, two
  accounts, encrypted sends, restored sessions and explicit sign-out.
- Check GNOME and KDE notification delivery/clicks under Wayland and X11,
  including minimized windows, focus changes, threads, two accounts, previews
  off, mute, daemon restart and sign-out while a post is pending.
- Measure native close and Ctrl+Q, including a blocked UI and pending network
  work; verify no surviving Bloat process or hidden background helper.
- With work pending, end the process with SIGTERM and log out or shut down on
  GNOME (session manager) and KDE (SIGTERM), then check on restart that the
  workspace and preferences were saved and no export staging file remains.
- Launch from the desktop entry with a deliberate startup refusal (lease held
  by another session, data directory mode 0755) and check the error dialog.
- Save new files and replacements to a FUSE or 9p mount without hard links or
  rename flags.
- Check second-launch activation, competing session buses and crash recovery.
- Install the audited package on the intended desktop and check the launcher,
  icon, unread badge and browser sign-in from the installed entry.
