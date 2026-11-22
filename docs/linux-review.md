# Linux branch review — 2026-11-22

Reviewed the 16 commits from `origin/master` at `ee87fc5` through `origin/Linux` at `624882c`. The original findings came from a source review on Windows. The follow-up below records the fixes and Linux runtime checks.

## Original runtime findings

### P1 — Export cleanup can block the quit watchdog

At the 200 ms deadline, the watchdog calls `DiscardUnpublishedExports(false)` before `_exit()`. Only the mutex acquisition has a time limit. Once the watchdog takes the lock, it calls `unlink()` synchronously for each named staging file. If the GTK thread has stalled and an export is on an unresponsive NFS mount, the watchdog itself can hang. Start best-effort cleanup when quit begins and keep final termination independent of filesystem I/O. [Watchdog callback](../apps/bloat/linux/runner/my_application.cc#L407) · [Staging cleanup](../packages/desktop_services/linux/linux_files.cpp#L436)

**Linux regression check.** Run the quit path in a child process with a named export in progress. Hold the cleanup operation past the deadline using a controllable test double. Confirm from the parent that the child exits within the watchdog budget plus scheduling tolerance while cleanup is still blocked. Also verify that an ordinary quit removes the named file on a responsive filesystem.

### P2 — A transient activation failure disables later notifications

If `StartServiceByName` fails while the daemon has no owner, the callback marks capabilities ready with empty settings. Subsequent settings and delivery requests reuse that cached result. A daemon that starts only on demand can stay unavailable until another application starts it or Bloat restarts. Allow a later request to retry a transient failure, with bounded backoff. [Activation callback](../packages/desktop_services/linux/notifications.cpp#L252) · [Cached settings](../packages/desktop_services/linux/notifications.cpp#L286)

**Linux regression check.** On the private session bus, have the fixture fail its first restart after the daemon exits. Let the next activation succeed. Send another message and verify that it reaches the new daemon without restarting Bloat or starting the daemon externally.

### P2 — Copied links can disappear or trigger an attachment error

For a clipboard offering only `text/uri-list`, the plugin reads the links and returns an empty attachment result. The composer then requests text separately and can insert nothing because the owner offers no text target. A second failure occurs with mixed-case schemes such as `HTTPS://example.invalid/page`. GLib preserves the scheme's case and the lowercase-only comparison sends the link through local-file handling. Preserve the URI text when the text fallback is unavailable and compare schemes case-insensitively. [Link classification](../packages/desktop_services/linux/linux_files.cpp#L202) · [Clipboard result](../packages/desktop_services/linux/linux_files.cpp#L699) · [Composer fallback](../apps/bloat/lib/features/composer/message_composer.dart#L1097)

**Linux regression check.** Paste a URI-only selection into the composer and assert the inserted text. Repeat with a mixed-case HTTPS URI and with a clipboard offering both URI and text targets. Check that each paste inserts the expected text once and creates no attachment. The current fixture checks only that its attachment list is empty. [Clipboard fixture](../packages/desktop_services/linux/test/linux_files_test.cpp#L614)

## Additional test gaps

- **Exercise both export staging modes.** The test sets the expected open staging-file count from `__linux__`, but the destination filesystem determines whether `O_TMPFILE` succeeds. A Linux test directory on NFS can correctly contain one named staging file and fail the assertion. Exercise anonymous staging and force the named fallback independently. Verify anonymous-file cleanup after abrupt exit, and named-file cleanup after cancel, disposal, and application quit. [Staging expectation](../packages/desktop_services/linux/test/linux_files_test.cpp#L69) · [Child-process test](../packages/desktop_services/linux/test/linux_files_test.cpp#L413)
- **Prove a fresh coalesced card was delivered.** One card is already visible before the three-message burst. If all three desktop updates are dropped, the existing card still satisfies the assertion. Capture the fixture's `Notify` call count before the burst, wait for a new call, and verify that the resulting card is the only visible one for that conversation. [Notification acceptance test](../apps/bloat/integration_test/linux_notifications_test.dart#L235)

Run `dart tool/test_linux_native.dart --nix` and `dart tool/test_linux_app_notifications.dart` on the Linux host after the fixes. Include the desktop clipboard/composer cases in the display-backed run. Record the tested commit, staging modes, observed watchdog exit time, and fixture results here.

## Merge conflict with Windows

`git merge-tree --write-tree --name-only origin/windows origin/Linux` reported one content conflict, in `apps/bloat/lib/main.dart`, between Windows `48f7b2c` and Linux `624882c` (common base `ee87fc5`). At integration, preserve both startup behaviors. Keep the Windows-only `unawaited(resumeWindowsSignInCleanupAtStartup())` call and its imports. Keep Linux's call to `openAppWindows()`, which returns null on Linux so the app starts with a single window. Verify that Settings and About open in the main window on Linux and have the Windows agent confirm failed-sign-in cleanup still resumes on startup. [Linux entry point](../apps/bloat/lib/main.dart) · [Windows entry point at the reviewed revision](https://git.cypherstack.com/slop9000/bloat/src/commit/48f7b2c96dc1ffabab06221cd6a7236b957a715d/apps/bloat/lib/main.dart)

## Follow-up on the desktop merge

The merge at `841f82c` preserves Windows failed-sign-in cleanup and Linux single-window startup. The fixes at `693bd8f` were tested in a local Debian 12 ARM64 guest under QEMU software emulation.

| Finding | Change and verification |
| --- | --- |
| Quit watchdog | The watchdog owns the 200 ms hard exit. An orderly shutdown arms it before touching the filesystem. Forced quit gives named-file cleanup a separate thread during the final 50 ms. A child process wrote a partial export. The parent observed exit 209 ms after arming the watchdog, both on a responsive filesystem and with a five-second stall injected into cleanup. The original destination survived both runs. |
| Export staging | Tests probe the actual filesystem for anonymous-file support and separately force the named fallback. Both modes ran on Debian. The checks cover abrupt exit with anonymous staging and cancellation, disposal and quit with named staging. A stuck destination can retain a hidden staging file after forced exit. |
| Notification restart | A private D-Bus service fails one activation after its daemon exits. A later post starts a new daemon after the one-second cooldown. Its recorded calls contain both the original post and the post after recovery. |
| Clipboard links | The GTK X11 fixture offers a URI list on its own and alongside a text target. It verifies the exact returned text for both, including mixed-case HTTPS and multiple links. A second check pasted three real GTK selections into the running Flutter composer on X11. The lowercase URI, mixed-case URI and offered plain-text label each replaced the selected text exactly once, left the caret after the inserted text and staged no attachments. |
| Coalesced cards | The acceptance check waits for the selected live timeline to paint before testing focused-room suppression. It records the log position before the message burst and requires the only visible card to come from a new notification after that position. |

All seven desktop-service CTest executables and the runner policy test passed on Debian, including the Flutter method-channel codec. The X11 clipboard and drag-and-drop fixture passed on a virtual display. macOS also passed the five available Nix-hosted native checks.

The encrypted notification test used a local Matrix homeserver and peer, a private D-Bus session and Openbox. It passed focused-room suppression, fresh coalescing, quiet and background delivery, click routing, withdrawal after reading and signing out, preview preferences and delivery after a notification daemon restart.

Flutter 3.50.1 built both Linux ARM64 debug and release bundles. Each bundled `libbloat_core.so` matched the pinned SHA-256 (`6e5d5044865fe9a6daaf53007654cc363d39870778160bc958d35c20bf53b383`). The release smoke test opened a visible Bloat window and Ctrl+Q exited with status 0 in a session with an unlocked disposable keyring. In the initial bare session the desktop opened a keyring prompt and the shortcut check timed out while that prompt was open.
