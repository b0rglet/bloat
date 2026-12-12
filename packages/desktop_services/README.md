# desktop_services

Private Flutter plugin for desktop OS mechanics. Bloat uses its macOS, Windows
and Linux implementations for notifications, window focus/visibility, browser
authentication, file dialogs, clipboard images/files and file drops. It depends only on the
Flutter SDK. It does not depend on Matrix, Rust, Glass or a binding generator.

The iOS implementation uses ASWebAuthenticationSession for browser callbacks
and the system Photos and document pickers for streamed file intake. Bloat's
iOS Runner owns APNs registration and notification routing.

The Android implementation provides protected storage, browser sign-in and
file intake. Sign-in opens a Custom Tab in the app's task through the Custom
Tabs intent extra, with no AndroidX browser library; the app declares the
callback scheme on a single-task activity, which receives the callback and
closes the tab, and returning without it reports `cancelled`. Private
sessions are refused as `unsupported`, since Android browsers do not offer
them to apps. Files come from the system document picker and photos and
videos from the system photo picker, or the document picker limited to those
types where the photo picker is missing. Each selection stays open until
Dart closes it; a provider stream that cannot seek is copied to the app's
cache first. Every other service reports `unsupported` until its Kotlin
implementation and tests exist; see the
[Android plan](../../docs/android-plan.md).

Linux implements GTK window focus/actions, asynchronous freedesktop
notifications through GIO, Secret Service storage, launcher-entry badges and a
launcher for the current desktop's notification settings, plus GTK file
dialogs, clipboard files and images, drops, atomic exports and browser
sign-in through the installed desktop entry's URI scheme. Its backend shares
the portable notification gate and callback route parser with Windows. See [Linux implementation and acceptance](../../docs/linux-support.md)
for dependencies, checks and runtime limitations. macOS declares a minimum of
12.0; the current real-OS acceptance machine runs 27.0.1.

The [Windows implementation](../../docs/windows-support.md) targets Windows 11
x86_64 and ARM64. Bloat registers the adapter explicitly with its primary lease
and router before Dart uses native services. Notifications, COM/protocol
registration, DPAPI storage/migration, browser callbacks, dialogs, clipboard,
drops and window operations are implemented. Both CPUs are cross-compiled. On
Windows x64 the native fixtures and a synthetic toast activation have passed;
interactive acceptance on x64 and all native acceptance on ARM64 remain
outstanding, as the Windows guide records. There are no temporary readiness
flags or validation-based sign-in refusals.

## Platform boundaries

`lib/desktop_services.dart` is the stable public entry point. Shared values and
events live in `lib/src/models.dart`; the typed channel client and engine-local
Dart state live in `lib/src/services.dart`. Native macOS mechanics live under
`macos/desktop_services/Sources/desktop_services`. Consumers use the public entry
point rather than importing `src` files.

| Responsibility | Owner |
| --- | --- |
| OS notification delivery, focus, windows, file dialogs, clipboard, drops, browser sessions | This plugin, with an implementation per supported OS |
| Preview preferences, Matrix push/read decisions and opaque account routing | Bloat's `lib/platform/desktop_services.dart` and core coordinators |
| Credential namespaces, account records, archived store keys and sign-out intent | Bloat; Keychain on macOS, the private DPAPI service on Windows and libsecret on Linux |
| Reusable Windows protection, private permissions and transaction/ownership mechanics | This plugin's Windows implementation |
| Quit/save decisions, application identity, URL registration and process termination | Bloat's coordinator and each native runner |
| Matrix sync, crypto, durable send queue and native library builds | `bloat_matrix` |

Extend this plugin when adding platform services. Flutter supports multiple
platform implementations in one plugin and optional separate platform packages;
see [Flutter's plugin structure](https://docs.flutter.dev/packages-and-plugins/developing-packages#federated-plugins).
Separate implementation packages become useful if an actual port needs separate
dependencies, ownership or release cadence. The shared typed API is the useful
boundary now.

A port also needs work outside this plugin: a verified Matrix native build/hash,
secure-storage and application-preference persistence, browser callback
registration, and runner-specific close/reopen/quit behavior. In particular,
Bloat's macOS `DesktopPreferences.swift` owns its UserDefaults keys, and
`AppQuitPresentation.swift` integrates the application's approved exit with
AppKit/Flutter termination. They are application host integration.

Select implemented services with ordinary platform checks and report actual
capabilities/errors. Record native acceptance separately. Mocked channel tests
verify API behavior, not Windows runtime behavior. Preserve cancellation,
bounded data, cold activation and process/engine ownership when adding a port.

## API

```dart
import 'package:desktop_services/desktop_services.dart';

const desktop = DesktopServices();
final capabilities = await desktop.capabilities();
if (capabilities.notifications) {
  final permission = await desktop.notifications.settings();
  // Request authorization only from an explicit application/user action.
  await desktop.notifications.configure(
    const NotificationConfiguration(enabled: true),
  );
  await desktop.notifications.setScope('opaque-account-instance');
}
```

Separate typed services are available at `notifications`, `window`,
`authentication`, `files` and protected `storage`. On macOS, an optional opaque
storage `scope` groups records into one Keychain item; its serialized native
record operations preserve unrelated keys and never delete an item after a
failed update. A process-wide queue serializes calls; competing processes receive
retryable `notReady` while another holds the vault lock. Bloat chooses its
application/fixture namespace. Windows keeps
its existing unscoped DPAPI store; explicit scopes are rejected there. Linux
keeps unscoped records in one Secret Service item per application and rejects
scopes; libsecret and its unlock prompts run on a storage thread, never on the
GTK main loop. Its first request imports records left by `flutter_secure_storage`
once. Android keeps unscoped records in app-private preferences and rejects
scopes. Each value is encrypted with AES-GCM under a non-exportable Android
Keystore key, with the record's key as associated data, on one worker thread;
a record that fails to decrypt is reported as `failed`, never deleted. Keys
and values follow the Windows store's limits.
`DesktopException` distinguishes unsupported,
denied, cancelled, not-ready, invalid-input and failed operations. Picker
cancellation throws `cancelled`, an empty clipboard selection is an empty list,
and save-dialog cancellation returns `false`. A missing implementation is never
treated as successful delivery or a cancelled picker.

On macOS, an embedding host can register additional windows from the same Flutter
engine through its published `DesktopServicesPlugin`: call
`bindWindow(viewId:window:primary:)` with the SDK view ID and an already validated,
engine-owned `NSWindow`, then `unbindWindow(viewId:)` before destroying it. Binding
returns false if the attached Flutter root cannot be resolved. The plugin accepts
no native pointer or window handle from Dart. Legacy implicit-view hosts need no
registration change.

`DesktopServices(viewId: id)` targets that registered window for window controls,
file dialogs and browser authentication. Its events contain only that view's
focus changes plus global display-preference changes. The default client keeps
primary-window focus, notification activation and file-drop events;
notification policy and storage remain shared
within the engine. Drops belong to the primary window. Explicit view targeting
is currently macOS-only and rejects unavailable views rather than falling back
to another window. Only the default client may dispose engine services.

On iOS and macOS, `displayPreferences.read()` and
`DesktopDisplayPreferencesChanged` report Reduce Transparency. macOS also
reports Show Scroll Bars. On macOS, `window.setGlass(true)` installs a native
material behind the window’s Flutter scene and preserves its controller and
drop host. Passing `false` restores opaque backing. The app chooses which parts
of its scene are transparent.

On macOS, `spelling` gives Flutter text the system spell checker, which uses
the user's spelling languages and dictionary. `check(text)` returns misspelled
UTF-16 ranges; `NSSpellChecker` checks in the background. `guesses(text, word)`
returns corrections for one word. Each takes several milliseconds, so ask only
for a word the user is correcting. `ignore(word)` lasts until the engine's
services are disposed; `learn(word)` adds it to the user's dictionary, which
every app shares. Other platforms reject these calls as `unsupported`. The app
chooses what to check and shows the corrections. Never log the text, ranges or
guesses: they are message content.

`timeZones` answers for IANA zones such as `Europe/Berlin`. `current()` names
the device's zone, or null when the system names none; `offsetAt(zone,
instant)` gives a zone's UTC offset, or null for a zone the system does not
know. macOS asks Foundation, re-reading the system zone each time, and rejects
`GMT+5`-style names, which Foundation would invent as fixed offsets east of
UTC. Linux reads TZif files from `$TZDIR` when absolute, otherwise
`/usr/share/zoneinfo`, including their POSIX footer rules, and finds its own
zone from `$TZ`, `/etc/localtime` or `/etc/timezone`; a rule in `$TZ` names no
zone. Zone names cannot leave the zone directory, files over 256 KiB or with
leap seconds are unknown zones, and parsed zones are cached. Windows, Android
and iOS report `supported == false` and reject these calls as `unsupported`.
Check names from elsewhere with `DesktopTimeZones.isZoneName`; `offsetAt`
rejects malformed names as `invalidInput`.

`DesktopMediaPlayer` embeds macOS AVPlayer controls for an allowlisted audio or
video format. Callers fetch and decrypt attachments themselves, then pass at
most 16 MiB of bytes; the player receives no network URL and writes no plaintext
temporary file. A memory resource loader supplies byte ranges, forbids external
container references, and releases the source when its view/window/engine closes.
Retained panes with a disabled `TickerMode` release playback too; revealing the
pane creates paused controls again.
Opening the player does not autoplay. `DesktopMediaPlayer.supports(mime)` gates
the current macOS implementation; Windows/Linux and other formats need a Save
workflow instead. Native codecs can still reject a malformed or unsupported
codec inside an otherwise supported container, reported through `onError`.

The headless native media check creates synthetic silent WAV and H.264 fixtures,
checks actual player readiness and decoded video output, and verifies resource
bounds and teardown. It does not replace packaged-app visual or physical-audio
acceptance. Flutter channel tests cover source replacement, hidden-pane release,
errors and platform gating.

`DesktopVideoTexture` (macOS and iOS, which share the frame code) is a
Flutter texture that native code fills with `CVPixelBuffer`s, so video frames
never pass through Dart. `create()` returns
its texture ID, for a `Texture` widget, and the address of a sink block to hand
to the producer: 40 bytes, 8-byte aligned, holding a `UInt64` version (1), a
context and the C functions `retain(context)`, `release(context)` and
`push(context, CVPixelBufferRef)`. `push` borrows the buffer for the call and
may come from any thread; frames that arrive together notify Flutter once, on
the main thread. `dispose()` unregisters the texture and ignores later pushes,
while a producer's retained reference keeps the block valid until it releases
it. Other platforms report `unsupported`. The headless native video check
drives a block as a producer does (cross-thread pushes, coalescing, close and
release) with synthetic pixel buffers.

One file panel and one browser session remain allowed per engine. Their anchors
are captured when the operation starts; closing/unbinding its window cancels
the pending replies and its panel/browser session without changing another
window. Native credential fields resolve their actual host when returning
keyboard focus. Window creation, settings contents, account ownership, and quit
policy remain with the application.

Notification fields are defined by
[`DesktopNotification` and `NotificationAction`](lib/src/models.dart); operations
live in [`DesktopNotifications`](lib/src/services.dart). Their opaque identities
have separate roles:

| Field | Meaning |
| --- | --- |
| `scope` | Opaque owner registered by `setScope` or `setScopes`; isolates notification actions and cleanup. |
| `identifier` | Stable OS replacement key. Reusing it replaces that card's retained alert. Use distinct identifiers for independently replaceable cards, including across scopes; the plugin does not add a scope prefix. |
| `target` | Routing and cleanup group returned in activation actions and passed to `clearTarget` or `markViewed`. Multiple independent cards can share this group. |
| `visibilityTarget` | Content key matched against `updateView(suppressedTargets: ...)` for focus suppression. Defaults to `target`; routing and cleanup still use `target`. |
| `marker` | Identifies the content for deduplication, viewed-marker suppression and activation. Must be unique within a scope. |

The caller owns preview text, mute/mention rules, aggregate unread count, and
decisions about what was actually read. `post == true` means OS acceptance;
Focus, sound and visible presentation remain OS decisions.

`configure` invalidates in-flight requests. Disabling delivery cancels pending
requests and retains delivered cards for supported cold activation. Use
`clearDelivered: true` when turning notifications off or changing to a more private
presentation. A native revision also rejects older requests encoded while
configuration was being acknowledged. The application
must construct new posts using its current privacy choice. Bloat serializes its
preference updates, changes outgoing content before configuring the native
service, and persists the preference only after the native privacy change.
Each badge count update also invalidates previous settings lookups, including
when the new count clears the badge.

For concurrent owners, register the complete eligible set with `setScopes` and
configure each owner with `configureScope`. Scoped configuration invalidates
only that owner's pending posts; use the optional `scope` on `updateView`,
`markViewed` and `clearTarget`, and `clearScope` for an owner's delivered cards.
Remove a signed-out owner from `setScopes` so stale activations cannot reopen
it. A cleanup-only account is not an eligible owner. Keep one application-level
consumer of `takeActions()` and one publisher of the aggregate badge; the plugin
does not decide which account or conversation is selected.

Pass viewed opaque markers to `markViewed`; an older marker cannot clear a newer
unseen replacement. It invalidates matching posts already in progress, even if
their markers later leave the bounded viewed history.
`updateView(suppressedTargets: {...})` replaces the set of
opaque content targets suppressed while the window is focused. An empty set
clears this suppression without marking anything read. Multiple visible content
areas can be suppressed together while other targets in the same routing group
remain eligible. Native code rechecks this set, focus, scope, configuration and
viewed markers at delivery/presentation time. Once focused visibility suppresses
a pending post, hiding that content or losing focus cannot replay it.
`setScope(null)` explicitly unbinds a logged-out
account, clears mismatched native actions and prevents stale actions from opening
a window. It differs from the initial unbound startup state.

## Activation and lifecycle

Subscribe to typed `DesktopEvent`s. `NotificationActionsAvailable` signals that
`takeActions()` can drain buffered actions. Wait until account restoration is
ready before draining them. Native cold-start buffering is bounded to 32 actions;
action replay tracking is bounded to 64, event deduplication to 512, and viewed
marker suppression to 1,000.

`NotificationActionsAvailable.newAction` is true for a newly received OS click
and false when startup, scope binding or cancelled quit reannounces an existing
queue. Capture the host's navigation/composer intent when a new click arrives;
retain that baseline across delayed drains and routine wakeups. An initial cold
queue uses the host's startup baseline. On cancelled quit, Windows reannounces
preserved actions after native dispatch resumes; the host must retry navigation
after its own quit transition also unblocks account activation.

UserNotifications has one process delegate. The first plugin engine owns it;
secondary engines report notification capability false and reject notification
operations with `notReady`. Their own window/files/authentication capabilities
are independent. Disposing a secondary engine cannot take ownership from the
primary engine. The coordinator uses weak ownership, not a global Flutter sink.

Call `dispose()` before destroying a custom engine. It ends the event stream,
removes observers/drop handling, cancels browser sessions and file dialogs, and
settles pending replies once. Subsequent operations fail with `notReady`.
macOS's plugin protocol does not supply the iOS detach callback; explicit disposal
is the contract for custom engine owners. Native deinitialization and process
termination also end remaining observers/browser work. Bloat keeps the service
bound during its withdraw/reopen quit flow. On macOS, closing the main window
keeps the engine and sync alive. Windows and Linux main-window close initiates quit.
On macOS/Windows, explicit disposal preserves already delivered OS notifications
for cold activation; logout separately clears them and unbinds the scope.
Linux actions require a live client, so disposal attempts to withdraw cards.
Bloat also requests withdrawal when suspending Linux notifications for quit;
the short process deadline does not wait for the daemon. Linux keeps routing
only in memory and reports no cold-launch support.

For a window whose root view is the Flutter controller's view, file drops use
an AppKit container controller that retains the original as its child. Disposal
restores that original controller. Hosts do not need a separate strong retain;
custom nested-view embeddings keep their existing hierarchy and file-dialog API.

The application retains its identity, callback schemes, entitlements, runner
lifecycle and signing. Optional Info.plist keys configure the persistence
namespace and metadata routing keys:

```xml
<key>DesktopServicesNotificationNamespace</key><string>notification</string>
<key>DesktopServicesNotificationRoutingKeys</key>
<dict>
  <key>scope</key><string>account</string>
  <key>target</key><string>room</string>
  <key>marker</key><string>event</string>
</dict>
```

Bloat uses these to preserve its earlier seen-event storage and notification
metadata, including actions received before Dart runs. Without configuration,
the namespace is `desktop_services.notifications` and metadata keys are
`scope`, `target`, `marker`.
macOS stores seen markers as `[scope, marker]` pairs under `.seen.v2`. Migration
preserves legacy `.seen` entries with exactly one `|`; entries with multiple
separators are ambiguous and are discarded. Delimiters in new opaque values are
preserved without collisions.

## Files and authentication

File selection accepts up to four nonempty regular files. Native sources expose
opaque handles and metadata; `DesktopFile.openRead()` reads at most 256 KiB per
chunk without a total-size cap. Close a selection when it is queued or discarded.
Security-scoped grants stay held while a source is open. Clipboard PNGs preserve
their original bytes; TIFF/DIB conversion preserves pixel dimensions. Pasted image
data (PNG, or a bitmap, TIFF or other image format converted to PNG) has
`DesktopFile.clipboardImage` set; a file copied in a file manager does not,
although the manager usually also offers its name as text. Clipboard
decoding has a 64-megapixel/256-MiB memory safety bound, separate from file size.
Windows virtual-file providers currently have a 16-MiB interop buffer limit;
save larger virtual items to a normal file before attaching them.

`files.beginSave(name)` returns an opaque `DesktopFileSave`, or null on picker
cancellation. Await each `write(chunk)` (at most 256 KiB), then `commit()`; always
`cancel()` if the operation does not finish. After all writes succeed, commit
publishes the file atomically, except on a Linux filesystem with neither
no-replace renames nor hard links (some FUSE and 9p mounts): there a new file's
name is reserved with an empty placeholder that the staged file then replaces,
which other programs can briefly see (see the Linux guide). macOS uses
Foundation’s private replacement directory on the destination volume. Windows
stages a `.bloat-export-*.tmp` file beside the destination, created with the
destination's permissions (or the folder's inherited ones for a new file), and
replaces the destination with it by handle. Where the volume cannot do that
(FAT, exFAT and some network shares), the destination is released and replaced
by name, so other writers are excluded only until that moment and the replace is
only as atomic as that filesystem's rename. A process kill can
leave the staging file behind. No app-owned persistent plaintext cache is created. An
engine can have one file dialog at a time. On Windows and Linux, source reads
and export writes run apart from dialogs, so an open dialog does not pause a
transfer in progress. Linux implements file selection and export through GTK and opens browser sign-in in the default browser.

Drops remain disabled until `files.setDropContext` binds a
`DesktopDropContext(context: opaqueOwner, epoch: destinationRevision)`. Change
the revision whenever the destination changes and pass null when it closes or
the account ends. Native code captures the context before reading files and
returns it on both drop success and failure events. It rejects completions after
a native context change; consumers must also check the captured context against
their current destination because a context update can still be crossing the
platform channel. Bloat shares this state across room/thread composers and
invalidates it synchronously during account teardown.

Browser authentication accepts HTTPS or loopback HTTP and a caller-provided
registered callback route. Both native and Dart code check the returned scheme,
host and path. The SDK/application still owns OAuth state, nonce, PKCE and token
exchange. One browser session is allowed per engine; cancellation and disposal
complete its pending result once.

On macOS, `DesktopCredentialFields` embeds a native username field and secure
password field directly in the Flutter layout using `AppKitView`. The fields
use AppKit's `.username` and `.password` content types so macOS owns Passwords
AutoFill and any authentication prompt. There is no separate credential sheet.
The application keeps its sign-in action and reads a current pair through
`DesktopCredentialFieldsController.read()` before submitting. Each native view
has its own channel, edit revision, focus traversal and cleanup. Theme/disabled
updates never replace text; stale edits cannot overwrite programmatic changes.
Widget disposal clears its fields and editing buffers. Temporary compositor
detachment while scrolling preserves values. This widget is macOS-only;
applications retain their normal controls on other platforms. Synthetic tests
cover editing, paired reads and lifecycle; real Passwords and Touch ID selection
still require a local user check.

Paint decorative card borders before these fields. Flutter overlays painted
above a platform view exclude their bounds from native mouse hit testing.

## Validation

Run `flutter test` in this package and `bash tool/test_desktop_native.sh` from the
workspace root. Package tests cover error/capability semantics, bounded payloads,
serialization, callback routing and event subscription cleanup. Swift state tests
exercise cold binding, explicit logout, stale scopes, delayed configuration,
read/focus races and bounded queues. The spelling test uses the system spell
checker and only per-document ignores, never the user's dictionary. The time
zone test reads Foundation's rules and changes no settings; the Dart tests read
this machine's zone directory when it exists, alongside synthetic TZif files.

Use `bash tool/test_desktop_native.sh --headless` without desktop interaction.
It runs the Foundation state tests and compiles the AppKit host regression,
then explicitly skips that regression's window-based runtime check.

`bash tool/test_desktop_engines.sh` runs two real, windowless Flutter engines.
It checks notification ownership, unavailable windows, stream completion,
cancellation of a held native reply, and the primary retaining ownership after
secondary teardown. It uses a separate app identity and requests no permission
or alerts. Worker entrypoints live in `bridge_smoke_test.dart`; the direct build
avoids the integration runner's wrapped entry library. Real notification and encrypted media
acceptance use `tool/test_notifications.sh`, `tool/test_notification_lifecycle.sh`
and `tool/test_matrix.sh desktop`. These require the relevant native desktop
session; a successful mocked channel test does not establish OS behavior.

`dart tool/desktop_engine_test.dart --credentials` adds a brief, non-activating
window with synthetic credentials to test the rendered native fields, focus,
paired reads and disposal. Add `--release` to check the release engine. It does
not access Passwords or test biometric authentication.

`lib/testing.dart` exposes native inspection only in debug builds with
`DESKTOP_SERVICES_ACCEPTANCE=1` or the fixture-only `DesktopServicesTesting`
bundle flag. It is not a production notification API.
