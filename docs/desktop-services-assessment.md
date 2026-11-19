# Desktop services package assessment

Date: 2026-10-29. Initial design assessment, updated after the private extraction. Nothing is published.

This is a historical design assessment. The current
[plugin contract](../packages/desktop_services/README.md) and
[Windows guide](windows-support.md) describe the implemented platform services
and remaining native acceptance checks.

## Recommendation

The recommended private `packages/desktop_services` plugin is now implemented.
It gives Bloat typed APIs for notifications, windows, browser authentication,
clipboard images, drag/drop and file dialogs, with one initial macOS implementation.
Split into federated packages only when independent ownership or dependencies
justify additional manifests and interfaces.

The benefit is a clear, testable OS boundary and a place to implement Linux/Windows behavior. Moving files alone will not improve notification reliability or performance. Correct activation handling, lifecycle cleanup and honest capability reporting will.

## Implemented result

The private `packages/desktop_services` plugin now supplies typed notification,
window, authentication and file services. Its only runtime dependency is Flutter.
The macOS sources contain the platform implementation, file adapter and a small
notification state gate. Linux and Windows explicitly report unsupported services.
See the [package API and lifecycle contract](../packages/desktop_services/README.md).

Bloat retains `NotificationCoordinator`, viewport/read tracking, aggregate unread
counts, previews, mute/mention rules and account decisions. Its Dart adapter maps
these to opaque native scopes, targets and markers. A 27-line Swift adapter still
persists Bloat's existing preferences in the runner; app identity, entitlements,
authentication callback and close/reopen behavior also remain there. Existing
notification metadata and seen-event keys are preserved through app configuration.
The earlier string-based app adapter remains an internal compatibility seam for
Bloat's injectable policy tests; it translates to the plugin's typed public API.

Native delivery rechecks scope, focus, viewed markers and configuration. Opaque
revisions reject stale preview requests, including requests serialized during a
configuration acknowledgement. Bloat serializes preference changes and applies
native privacy before persistence. Startup actions are bounded; explicit logout
cannot be mistaken for initial unbound startup. Secondary engines cannot take
notification ownership from the primary, and explicit disposal ends streams and
settles pending replies once.

Local validation includes the full unit/Rust check suite, Swift race/state tests,
a real two-engine teardown test, encrypted desktop/media regressions and native
OS notification acceptance. The post-extraction OS record verifies permission
revocation/restoration, actual logout cleanup, Focus, privacy, coalescing, room
routing, read-alert/badge clearing and closed-window actions. An isolated cold
fixture verifies OS Quit followed by a real card action starting a new process
with the same account and target event. See the
[acceptance record and remaining gaps](macos-notification-acceptance.md).

First-prompt denial, an immediate repeat request, the correct native Settings
pane, and an actual OS response delayed across real logout now pass the
2026-10-30 fixtures. Native sound-on requests, app-muted requests and a quiet
Matrix room also pass. Physical audibility remains unobserved; the user deferred
lock-screen acceptance. The cold fixture deliberately
isolates its application identity to avoid competing development builds; this
is not validation of multiple installed copies sharing a bundle identifier.

## Boundary

| Move behind the plugin API | Keep in Bloat or bloat_matrix |
| --- | --- |
| OS authorization/settings and delivery requests | Matrix push rules, muted rooms, mentions-only policy |
| Notification replacement/removal, actions and launch activation | Account isolation, event deduplication and read/seen state |
| Window focus/visibility events and showing a window | Which conversation is visible and whether it has been read |
| Badge mechanics and capability detection | Aggregate unread/mention count |
| Browser session launch/cancellation/callback transport | OAuth/OIDC state, nonce, PKCE, token exchange and SDK session |
| File dialog, clipboard image/file and drop mechanics | Attachment queue, encryption, downloads, cache and size policy |
| Native errors, cancellation and engine cleanup | Credentials and SDK store keys using the existing credential-storage adapter |

Do not make the plugin depend on `bloat_matrix` or Glass. Pass opaque action data rather than Matrix SDK objects, tokens or encryption keys. Preserve existing bundle identifiers, Keychain namespace and callback scheme during extraction.

Runner build integration also remains an application responsibility. An
incremental Flutter target change left the outer app signature referring to an
older embedded `App.framework` signature. The local build now verifies nested
signatures and refreshes a stale outer seal after embedding. Moving Swift files
to a plugin would not fix this kind of launch/packaging problem. Preserve strict
bundle verification and platform activation acceptance during extraction.

Some present Swift guards use account, room and read-event IDs. Preserve their protection during migration, then express the native portion as opaque scope/identifier suppression and cancellation. Do not accidentally remove the second delivery-time check while moving the first check into Dart.

## API design rationale

The design uses small typed services rather than one platform-facing `invoke(method, Map)` surface. This sketch motivated the implementation; the package README documents the actual API:

```dart
abstract interface class DesktopNotifications {
  Future<NotificationCapabilities> capabilities();
  Future<NotificationSettings> settings();
  Future<NotificationSettings> requestAuthorization();
  Future<PostResult> post(DesktopNotification request);
  Future<void> remove(Set<String> identifiers);
  Stream<NotificationAction> get actions;
  Future<List<NotificationAction>> takeInitialActions();
}
```

`PostResult.accepted` means the OS accepted the request; it must not mean the user saw a banner. Model `unsupported`, `denied`, `cancelled` and actual failures explicitly. Use typed enums/records, central serialization and native/Dart schema conformance tests. The current small manual channel protocol is reasonable; a generator is optional, not necessary for this extraction.

Provide separate `DesktopWindow`, `DesktopAuthentication` and `DesktopFiles` interfaces with capability results. Browser authentication must support one cancellable request and a validated callback URI; it must not expose a generic arbitrary URL callback as a successful sign-in. Keep notification action buffering available before Dart/account restore, drain it deliberately, and bound queues. Coordinate process-wide native resources but keep engine-specific subscriptions and results per plugin instance.

This follows Flutter's separation of app-facing API, platform interface and implementation. The extraction replaced the original Swift singleton's implicit lifetime with explicit engine ownership, detach and cancellation handling, checked with two real engines. [Flutter plugin architecture](https://docs.flutter.dev/packages-and-plugins/developing-packages).

## Platform differences the API must preserve

| Capability | macOS | Linux | Windows |
| --- | --- | --- | --- |
| Delivery | UserNotifications | XDG notification portal / desktop notification service | Windows App SDK app notifications |
| Authorization | Query/request user authorization | Desktop/backend dependent; do not invent an Apple-style permission prompt | OS/app settings and supported execution context |
| Replace/clear | Stable request identifiers | Portal string ID or daemon-issued numeric ID mapping | App notification IDs/tags/groups |
| Click while running | Native delegate | D-Bus action/activation | NotificationInvoked |
| Click after exit | App launch/delegate integration to validate | Exported application actions and desktop registration | COM/activation registration and early native routing |
| Focus/DND | Let the OS decide presentation | Desktop policy varies | Let OS notification policy apply |
| Badge | Dock | Optional shell integration; may be unsupported | Taskbar/badge integration, separately detected |
| Native browser sign-in | ASWebAuthenticationSession | Browser plus registered callback or protected loopback strategy | Browser plus registered callback or protected loopback strategy |
| File/clipboard/drop | AppKit and sandbox grants | Portal/GTK/desktop clipboard, Wayland-aware | Native dialogs, clipboard and drag/drop |

Apple owns notification settings, delivered/pending requests and delegate callbacks. Keep ordinary messages at ordinary interruption priority; do not try to bypass Focus. The API cannot promise banner/sound presentation from authorization alone. [UNUserNotificationCenter](https://developer.apple.com/documentation/usernotifications/unusernotificationcenter), [interruption levels](https://developer.apple.com/documentation/usernotifications/unnotificationinterruptionlevel).

Linux requires capability discovery: actions and persistence vary between notification services. The portal explicitly does not report whether a notification was presented, and supports notifications outliving the sending process through application activation. Prefer the portal for sandboxed distributions; test the relevant GNOME/KDE environments and Wayland activation. Do not assume an application can force keyboard focus. [Desktop Notifications Specification](https://specifications.freedesktop.org/notification/latest-single/), [XDG notification portal](https://flatpak.github.io/xdg-desktop-portal/docs/doc-org.freedesktop.portal.Notification.html).

Windows needs installer/identity and activation work alongside the plugin. Register notification activation before processing startup activation, buffer actions until Dart is ready, and test both running and exited application paths. Elevated applications cannot use these app notifications. Choose packaged/unpackaged distribution deliberately; a C++ Flutter runner is not a WinUI application merely because it calls notification APIs. [Windows notification overview](https://learn.microsoft.com/en-us/windows/apps/develop/notifications/app-notifications/), [activation quickstart](https://learn.microsoft.com/en-us/windows/apps/develop/notifications/app-notifications/app-notifications-quickstart).

These are implementation plans, not claims of Linux/Windows validation on this Mac.

The [2026-11-06 Windows preparation](windows-support.md) adds a concrete inventory,
build/storage blockers and acceptance sequence. It proposes evaluating the OS
toast/COM APIs first to preserve the source-only dependency boundary, with the
Windows App SDK as an alternative requiring deployment review. Neither backend
has been implemented or validated for Bloat on Windows.

## Performance and dependency implications

Retain platform channels for low-frequency OS operations. Rust FFI remains appropriate for the Matrix SDK and media bytes, but moving notification requests through Rust would add lifecycle complexity without a demonstrated performance benefit. A package boundary does not change the underlying transport cost.

Avoid new wrappers around working credential storage/path providers just to collect every native dependency into one package. Do not add six empty federated packages, new build generators or speculative tray/menu/global-hotkey APIs. Native platform dependencies may still be necessary on Windows/Linux; manual bindings do not remove those OS requirements.

Attachment transfer now uses opaque native file handles and bounded chunks
across the platform channel and Matrix FFI. Up to four selections are reviewed
together; the SDK's protected media store owns queued content. Explicit Save
uses an atomic native transaction. Full files are not accumulated in Dart, and
decrypted media is never staged in an app-owned plaintext cache. See
[encrypted attachments](encrypted-attachments.md) for platform and preview limits.

## Existing packages versus maintaining native implementations

A private facade does not require writing every platform backend ourselves.
`flutter_local_notifications` currently covers macOS, Linux and Windows. Its
maintainer documents remaining Linux activation integration, Windows package
identity restrictions, and the absence of a direct application-badge API. It
could be a backend, but it would not replace Bloat's policy, lifecycle and
activation acceptance work. [Maintainer documentation](https://pub.dev/packages/flutter_local_notifications).

Flutter's `file_selector` already supplies native open/save dialogs on all three
desktops and documents the macOS user-selected file entitlement. Adopting it is a
reasonable alternative if maintaining our small dialog adapter costs more than
its dependency graph. Clipboard images and drag/drop would still need coverage.
[Official file_selector documentation](https://pub.dev/packages/file_selector).

| Option | Benefit | Cost / decision |
| --- | --- | --- |
| Keep everything in the app runner | Fewest files today | Every new platform grows app-specific channels and makes reuse/testing harder |
| Private typed plugin with existing macOS implementation | Clear shared contract, small initial dependency footprint, preserves current behavior | We own native lifecycle, packaging and OS acceptance |
| Private facade over maintained third-party backends | Reuses broader platform implementations and fixes | Adds dependencies and adaptation; still must meet our activation/privacy requirements |

Recommend the second option initially, consistent with the preference for a
small dependency surface. Evaluate maintained backends per service when adding
Linux/Windows rather than committing to reimplementing all platform behavior.

## Incremental extraction and acceptance

1. Define typed contracts and error/capability semantics, backed by the current injectable tests. Inventory the real OS acceptance results separately from mocked policy tests.
2. Move macOS mechanics into a private plugin and keep a Bloat adapter with the existing defaults, privacy, account and read-state behavior. Preserve the callback/bundle identifiers and hash-verified Matrix build.
3. Replace global engine state, add detach/cancellation tests, and test notification click before account restore, close/reopen, logout/account switch, duplicate events, settings changes and previews-off behavior.
4. Run native notification/clipboard/drop/file-dialog acceptance on macOS. Use real OS UI automation for Focus and clicks where supported, and authenticated observation for lock-screen behavior and audible sound; submission success is insufficient.
5. Implement Linux with distribution registration and capability tests, then Windows with installer/activation tests. Keep unsupported features explicit until each platform passes native tests.

The extraction is worthwhile before adding Linux/Windows implementations. It should be a focused refactor after macOS acceptance, with no simultaneous change to Matrix notification policy and no expectation that one platform's semantics cover all desktops.
