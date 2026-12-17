# Linux multi-window status

**Decision (2026-11-22):** Linux Bloat has one window. Settings and About open
as panels inside the main window, as on Windows. Do not add Linux secondary
windows (Settings, About or anything else) until the
[checks below](#before-adding-linux-windows-again) pass on the pinned Flutter
SDK. If any check fails, Linux stays single-window.

macOS keeps its separate Settings and About windows; this decision is about
Flutter's Linux embedder only.

## What was tried

Linux had separate Settings and About windows from 2026-11-21 to 2026-11-22.
They used Flutter's experimental windowing API (`isWindowingEnabled`,
`WindowingOwnerLinux` and `RegularWindow`):

| Commit | Change |
| --- | --- |
| `54ef481` | Added `apps/bloat/lib/platform/linux_app_windows.dart` and the runner's `dev.slopbot.bloat/windows` channel, which adopted each window into the `GtkApplication` so Ctrl+Q worked there and a quit hid every window. Also added the real-app check `tool/test_linux_app_windows.dart`. |
| `f0ed000` | Updated the adapter for Flutter 3.50.1. |
| `89a1cea` | Added per-window file dialogs. The plugin found a view's GTK window and made the dialog transient for it. |

All of it was removed on 2026-11-22;
`git log --diff-filter=D -- apps/bloat/lib/platform/linux_app_windows.dart`
finds the removal. Restore from these commits rather than starting over.

## Why it was removed

### Destroying a window crashes on X11

Destroying a secondary Flutter view on X11 ends the process. On Flutter 3.50.1
the first destroy usually survives, but repeated open and close cycles abort:

```text
Gdk-WARNING: The program 'dev.slopbot.bloat' received an X Window System error.
The error was 'BadAccess (attempt to access private resource denied)'.
  (Details: serial 1397 error_code 10 request_code 150 (GLX) minor_code 26)
```

Minor code 26 is `X_GLXMakeContextCurrent`, and GTK treats the X error as
fatal. The crash was reproduced on Xvfb with Openbox and Mesa llvmpipe, first
on Flutter 3.47 and again on 3.50.1. The recheck changed `close` to destroy the
window controller, as macOS does. A real GPU driver was not tried.

The workaround hid a closed window, unmounted its content and presented the
same window when it was reopened. As a result, a window opened once kept its
GTK window, `FlView` and GL surface until Bloat quit.

Upstream reports to check (their status was not checked on 2026-11-22):

- [flutter#196709](https://github.com/flutter/flutter/issues/196709): destroying
  one of two `FlView`s on X11 ends the process with the same GLX `BadAccess`.
- [flutter#194399](https://github.com/flutter/flutter/issues/194399): disposing
  an `FlEngine` calls `eglTerminate()` on the process-wide `EGLDisplay`.
- [flutter#193530](https://github.com/flutter/flutter/pull/193530): a proposed
  fix for GLX/EGL context desynchronization in multi-window rendering.

### Other embedder limitations

- **No per-view focus events.** The Linux embedder sent none, so each window
  needed its own focus scope, moved by hand when GTK activated the window.
  Without it, Ctrl+, stopped working in the main window after Settings closed.
- **Startup warning.** Creating a window logged a harmless
  `g_signal_connect_object` critical.
- **No integration tests.** The integration-test binding crashed with secondary
  views. Windows could only be checked by a separate xdotool tool against the
  release app.
- **Internal APIs.** The adapter imported internal Flutter files
  (`flutter/src/widgets/_window.dart`, `_features.dart`) with
  `implementation_imports` and `invalid_use_of_internal_member` suppressed. They
  changed between 3.47 and 3.50.
- **Wayland untested.** Native Wayland secondary windows were never driven,
  because the test host had no way to inject input into Wayland clients. Only
  X11 was tested, under Openbox and under GNOME Mutter through XWayland.

### Gaps from macOS that remained

- Closed windows were never freed (see the crash above).
- Closing the main window quits on Linux, while macOS hides it and keeps
  syncing.
- There was no inactive-window styling. Appearance is per process, because GTK's
  dark preference is global, and Linux has no glass material.
- Drops, window state, focus, appearance and browser sign-in are main-window
  services in `desktop_services` on Linux. A request naming another view fails
  as `unsupported`.
- File dialogs needed `89a1cea`. Before it, About's **Save MPL source** always
  failed in the separate window.

## Before adding Linux windows again

1. **Upstream.** Check the reports above and the candidate Flutter release notes
   for Linux windowing changes, including whether windowing is still
   experimental.
2. **Destroy on close.** On the candidate SDK, restore `54ef481` and `89a1cea`,
   then make `close` destroy the window as macOS does. Add a repeated destroy
   cycle (at least 20 open and close cycles of Settings and About) to
   `tool/test_linux_app_windows.dart`. It must pass without a crash on:
   - Xvfb with Openbox (llvmpipe);
   - GNOME on X11 and XWayland;
   - a real GPU driver;
   - native Wayland.

   If destroying still crashes anywhere, stop. Do not ship the hide-and-reuse
   workaround as the fix.
3. **Wayland input.** Find a way to drive native Wayland windows in tests, such
   as a compositor with a test or virtual-input protocol, before claiming
   Wayland support.
4. **Focus and tests.** Check whether the embedder now sends per-view focus
   events, which would retire the focus-scope workaround, and whether the
   integration-test binding supports secondary views.
5. **Parity decisions.** Decide with the project owner:
   - whether closing the main window hides or quits;
   - inactive-window styling;
   - which per-view `desktop_services` operations Linux needs.
6. **Records.** Rerun the Linux checks in [Linux support](linux-support.md)
   and record the results in a dated benchmark record.

## Records

- [2026-11-21 x86_64 record](benchmarks/linux-desktop-x86_64-20261121.json):
  the first Linux windows, with the Flutter 3.47 limitations.
- [2026-11-22 x86_64 record](benchmarks/linux-desktop-x86_64-20261122.json):
  per-window file dialogs, Settings under GNOME Mutter, and the destroy recheck
  on 3.50.1.
