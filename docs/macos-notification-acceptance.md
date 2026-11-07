# macOS notification acceptance

The commands now invoke Dart tooling and a source-built Tuwunel 1.9.4 fixture.
Python execution is prohibited. The October OS evidence below predates this
tooling migration and remains historical. The November lifecycle runs validate
the minimized-window and cold-activation fixtures; they do not add a new
permission, browser, lock-screen or sleep/wake pass.
Headless tooling checks use `bash tool/check_tools.sh`. GUI acceptance remains
an explicit separate action; see the [migration notes](development.md#dart-only-tooling-migration-2026-11-03).

## Current evidence

### Lifecycle fixture rerun, 2026-11-07

Both minimized-window and cold-activation modes passed again on macOS 27.0.1.
The minimized case restored the same process; the cold case quit, retained the
OS card beyond banner expiry, and launched a new process. Both selected the
correct account, room and decrypted visible event, then cleaned the private
fixture. Existing notification and Accessibility permissions were used.

Local evidence is in
`.tools/notification-minimized/20261107T220751Z/report.json` and
`.tools/notification-lifecycle/20261107T221105Z/report.json`, with the actual
OS card actions alongside them. Both runs restored and verified normal Debug
products through the shared build helper. Final cleanup also attempts normal
restoration if teardown or evidence writing fails. Analysis, tooling/plugin
tests, headless native checks and Release-mode Swift typechecking passed.
This rerun adds no browser, lock-screen or sleep/wake coverage.

### Minimized-window notification click, 2026-11-05

`BLOAT_NOTIFICATION_MINIMIZED=1 bash tool/test_notification_lifecycle.sh`
passes on macOS 27.0.1 (26A434), using an isolated app identity and disposable
encrypted Matrix accounts. The actual system notification card restored the
same process, foregrounded its window, selected the expected room, and displayed
the decrypted target event. AppKit state changed from minimized/hidden/unfocused
to restored/visible/focused, and the native notification response count changed
from zero to one. Local evidence:
`.tools/notification-minimized/20261106T011515Z/report.json` and
`card-action.json` (timestamps are UTC).

Minimization is requested through macOS Accessibility. Window state is read
through the existing gated DEBUG inspection channel because this host stops
exposing the minimized window through Accessibility. The fixture presses the
real OS card immediately after checking minimized state; it never activates or
shows the app itself between minimization and the click. Notification routing
and window-restoration behavior are unchanged. Earlier setup attempts failed
while inspecting the minimized window through Accessibility and did not reach
the notification click.

This mode requires existing notification and Accessibility permissions and
does not change permission or Focus settings. It cleans its private account
and notifications, restores the prior foreground app, and rebuilds normal
`lib/main.dart` afterward. This is a result for the tested Mac, not coverage of
every macOS version or Spaces arrangement.

### Earlier acceptance

The October 31 ordered batch adds an explicit real-lock mode:
`BLOAT_NOTIFICATION_LOCK_SCREEN=1 bash tool/test_notifications.sh`. Run it with
someone available to unlock afterward. It uses the OS lock shortcut and sends
an encrypted peer message while locked. The completed run at
`.tools/notification-acceptance/20261031T234133Z/` passes native delivery, generic
private content, authenticated unlock, and post-unlock read/badge cleanup.
Its actual lock-screen screenshot shows **no alert**; delivery is not a visible
presentation pass. The second delayed-capture diagnostic at
`.tools/notification-acceptance/20261031T234830Z/` confirms an unlocked banner
and locked delivery/private content, but also shows no locked alert. It timed
out at the authenticated-unlock step; its post-unlock checks did not pass.
The fixture reached its teardown/report callback and restored the normal Debug
build. Subsequent signature, ABI/update and fixture-entry-point checks pass for
Debug, Profile and Release. The host's permission/Focus restoration UI could not
be verified while locked; this lock-only test body did not change those settings.

Read-only System Settings inspection finds Bloat's Lock Screen control enabled,
the global locked-screen control enabled, global previews set to When Unlocked,
and display-sharing notifications set to Notifications Off. Do Not Disturb was
off. These observations do not establish which OS condition prevented visible
presentation. The helper reads actual Accessibility controls; no private system
database is edited. See Apple's [notification settings](https://support.apple.com/en-ie/guide/mac-help/mh40583/mac)
for the separate app/global/display controls. The earlier deferral below is
historical. Physical sleep/wake is a separate gate: the current `VirtualMac2,1`
did not produce sleep/wake events in the previously recorded attempts.

The real-OS fixture has now run with disposable encrypted Matrix accounts and a
separate native helper application that takes foreground focus. It verified real
background banners (also visually inspected in screenshots), foreground
conversation suppression, generic private title/body, preview opt-in, one
retained notification per room, clearing retained previews, closed-window sync
and notification delivery, and reopening the main window. With Terminal control
access enabled, it also verifies Do Not Disturb suppresses a banner, a fresh
banner appears after disabling it, and real notification actions open the right
room and reopen a closed window. Reading clears the corresponding retained
alert. The fixture restores Bloat preferences and the original Do Not Disturb
state, and requests activation of the prior foreground application.

Latest complete post-extraction evidence: `.tools/notification-acceptance/20261029T234702Z/`,
including `report.json` and screenshots, on macOS 27.0.1. Earlier basic delivery
runs are retained locally under `20261029T191325Z` and `20261029T191627Z`.
These are private artifacts, not repository uploads. A newer complete pass is
recorded in the dated follow-up below. The fixture explicitly
asserts native focus transitions in both directions. The permission request
completed successfully in the first run;
first-prompt denial now has a separate fresh-identity OS pass below. Actual permission
revocation and reauthorization through System Settings now pass, as does real
backend logout clearing native content, pending actions and the Dock badge.

Cold activation also passes in
`.tools/notification-lifecycle/20261030T001501Z/`: macOS quits the first process,
the retained notification launches a different process, and Bloat restores the
same account and expected room/event. The fixture uses the same built runner
and Dart restore path under `dev.slopbot.bloat.notification-lifecycle`.
Credentials/control configuration remain in Keychain, and disposable state is
removed afterward. The copied outer bundle is signed and checked strictly;
nested frameworks remain intact and the fixture does not claim Bloat's auth scheme.

Isolation matters: competing Debug/Profile copies sharing the production
identifier can make LaunchServices select another copy. An initial unisolated
attempt exposed an old profiling entrypoint opening a blank window. Profiling
helpers now restore both products to normal startup. Distribution must still
maintain deliberate bundle registration; the isolated fixture does not validate
competing installations.

Run `bash tool/test_notifications.sh`; it builds the helper from
`tool/notification_automation.swift` and preserves an unchanged helper signature. The plugin's debug-only inspection channel
requires `DESKTOP_SERVICES_ACCEPTANCE=1` or the copied fixture's
`DesktopServicesTesting` bundle flag, and filters to the fixture's
active account. The fixture uses fully live Flutter frames and wall-clock waits,
so closing the window does not depend on test-rendered frames continuing.

Terminal is the responsible process for automation on this machine. In macOS
27 its permission appears under System Settings → Privacy & Security → Device
Control and Data Access. The helper now reports Accessibility, event posting and
screen capture available. Older releases call the control permission
Accessibility. The automation assumes this machine's English, single-display
Control Centre layout and refuses unexpected controls/cards.

Posted mouse events alone did not produce notification responses here. The
fixture now presses the actual system notification card through Accessibility;
both the native UserNotifications delegate counter and Dart room selection must
change. It never calls an application notification delegate to simulate a click.
An additional check confirms an unread Dock badge exists, brings the conversation
forward without pressing its notification, and waits for both the retained alert
and badge to clear. This distinguishes app-driven read cleanup from the OS
removing a clicked card automatically.
Focus changes use visible Control Centre controls, verify their state, and close
the panel before checking banner visibility. No private Focus database is edited.

Lock-screen presentation and physical audibility have not been observed. Native
sound-on requests, app-muted requests and a quiet Matrix room now pass below;
successful requests do not establish audible playback. First-prompt denial and
a delayed stale-account OS response after real logout also pass. Native state
distinguishes cold startup from explicit logout, rejects stale scopes and bounds
pending actions. Actual logout cleanup and cold relaunch have separate OS
evidence above. The user deferred the lock-screen check on 2026-10-30.

The earlier unit/policy and recorded-adapter desktop tests remain useful
regressions, but are distinct from these real OS observations. No fixture locks
the user's desktop. The opt-in real-OS fixture temporarily changes Do Not Disturb
and restores it even when an assertion fails.
UI helpers require an unlocked desktop and hold a temporary, bounded activity
assertion during tests. They restore permission and Focus settings afterward.

## Manual pass

Use Bloat with two test accounts in an encrypted room. The existing local server
can be inspected using `bash tool/matrix_server.sh status`; start it using
`bash tool/matrix_server.sh serve` if needed. Development credentials and recovery
keys are available only through the helper's `password` and `recovery-key`
commands in your interactive terminal. Do not put them into logs or this report.
Send from the second account using a Matrix client. Use harmless fixture text.
Record the macOS version, app build, alert style and preview settings with each
result. Change OS settings yourself and restore your preferred settings afterward.

| Check | Procedure and expected result | Observed |
| --- | --- | --- |
| First authorization | Enable notifications in Bloat. macOS asks if not determined. Deny once; Bloat shows a useful settings path and does not repeatedly prompt. Allow in System Settings for remaining checks. | Pass: fresh disposable identity, actual Don't Allow action, denied state, immediate repeat request and correct OS Settings pane |
| Background banner | Leave Bloat open in the background and send one peer message. One native notification should appear according to the OS alert settings. | Pass: OS delivery and visible native banner |
| Private default | With Bloat previews off, title/body contain no room, sender or message content. Check Notification Center too. | Pass: visible Bloat / New message banner |
| Preview opt-in | Enable previews and send a fresh peer message; verify the configured content, then turn previews off and check retained alerts are cleared/replaced appropriately. | Pass: visible preview and clearing old content |
| Focus | Enable a Focus mode that silences Bloat. A peer message must not bypass it. Check Notification Center according to that Focus's settings. Disable Focus and send a new message. | Pass: real Do Not Disturb on/off, retained delivery without a banner while on, fresh visible banner while off |
| Lock screen | Lock the Mac, send a peer fixture from the second client, then inspect presentation and preview redaction under the OS settings. Unlock and inspect retained notifications. | Native delivery/private content and unlock/read cleanup pass in the first run; no visible alert observed. Second diagnostic times out at unlock. Visible presentation remains unverified. |
| Sound | Test Bloat's sound toggle with OS sounds enabled and Focus off. A muted Matrix room stays quiet. | Native sound-on request, app toggle and quiet Matrix room pass; physical audibility remains unobserved |
| Focused/read | Read the active conversation at the live end and send a peer message. No redundant OS alert; after read dwell, app unread state clears. Scroll away and repeat; the unseen message remains unread. | Pass: foreground suppression, retained alert and Dock badge clear after reading without clicking; detailed viewport/read cases covered by regressions |
| Coalescing | Send several rapid peer messages while Bloat is backgrounded. Verify one room's notification is updated rather than a storm of banners. | Pass: one retained notification per room |
| Click while running | Click a notification for a different room. Bloat comes forward to that conversation. Reading clears the corresponding alert and unread badge. | Pass: system card Press action, native response, correct room and retained-alert clearing; app-driven Dock badge clearing is independently verified above |
| Window minimized | Minimize the window, send to another room, and click its notification. The same process restores and displays the target message. | Pass on macOS 27.0.1: actual OS card action, AppKit minimized state before/after, foreground PID, native response, correct room and decrypted visible event |
| Window closed | Close the window without quitting, send, and click the notification. Sync continues and the window reopens. | Pass: real delivery and system card action reopen the window in the correct room |
| Quit/cold activation | Deliver while running, quit Bloat, then click the retained notification. Verify launch and correct room after account restore. Incoming messages while fully quit do not generate local alerts. | Pass: isolated identity, actual OS Quit/card action, new process, same account and correct room/event |
| Account/logout | Deliver, then sign out or switch account. Old content and badge clear; stale clicks never open a room in the wrong account. | Pass: real logout clears alerts/actions/badge; an actual OS response held across logout is rejected afterward |
| Permission changed | Disable OS notifications while running, then refocus Bloat. Settings refresh and no misleading claim of delivery appears. | Pass: actual Settings revocation blocks delivery and clears badge; restoring permission permits fresh delivery |

Use OS presentation as the evidence. Successful submission to
`UNUserNotificationCenter` does not establish that Focus, sound or lock-screen
presentation worked. [Apple notification center](https://developer.apple.com/documentation/usernotifications/unusernotificationcenter).

### Historical target visibility, 2026-10-30 UTC

The cold-activation fixture now waits for the requested event in both the SDK
context (as decrypted text) and the rendered viewport. The updated run passes:
`.tools/notification-lifecycle/20261030T013346Z/report.json`. It records an actual
system notification action, normal quit of the first process, a fresh launch,
the same restored account, the correct room/event, and completed secure-fixture
cleanup. This goes beyond checking the room selection or retaining an event ID
in a notifier. Historical views preserve unread gaps and never report themselves
as the live end while the target is being positioned.


A post-SDK-patch cold rerun at `.tools/notification-lifecycle/20261030T025516Z`
confirmed normal quit but failed to find the temporary banner. The helper now
falls back to the actual retained Notification Center card. Its Swift build
passes; validating that fallback awaits the unlocked desktop. The next attempt
was correctly rejected before launch while the Login window was active.


### Post-SDK-fix retained-card check, 2026-10-30 UTC

`.tools/notification-lifecycle/20261030T122008Z/report.json` passes after the SDK
task-lifetime fix. The fixture waits eight seconds after the first process has
exited before pressing the actual system card. The helper can use Notification
Center when the temporary banner has gone. `card-action.json` records a successful
AX press; the report confirms a fresh process, the same account, the correct
loaded/decrypted/visible event, and secure-fixture cleanup. The host checks that
the desktop is unlocked immediately before pressing the card.

### Permission, settings, sound policy and delayed responses (2026-10-30 UTC)

`.tools/notification-acceptance/20261030T203537Z/report.json` is a complete pass
against native lock `68af19c69d81`. It repeats the running-window, closed-window,
Focus, read/badge, privacy, coalescing, permission revocation/restoration and
actual card-action cases. Screenshots from this run capture only the owned
fixture application window; the native banner/card actions are established by
Accessibility and the actual UserNotifications delegate response, not those
application-window screenshots.

The disposable Matrix account has explicit room push rules: one requests the
default sound, and the other notifies without a sound tweak. With OS sounds
enabled, the first produces `UNNotificationContent.sound`; the quiet room stays
silent, and Bloat's sound toggle removes sound even for the noisy room. Physical
audibility was not observed, so this is sound-policy/request evidence.

The final logout case holds **one response received from a real system card
press**, completes the OS callback promptly, logs out through Bloat's real
backend, then releases that same response through production scope validation.
The native gate rejects it, no action is queued, and the logged-out UI stays
logged out. The hold/release hook is debug-only, requires the acceptance flag or
fixture bundle flag, accepts no synthetic action and drops its held value during
engine disposal.

`.tools/next-permission-denial8.log` passes a fresh, isolated application identity
through the actual OS **Don't Allow** control, denied settings, an immediate
repeat request without another prompt, and the correct app's OS Settings pane.
On this macOS version the refusal can include an authorization error; the plugin
now reads the authoritative OS state and returns `denied` for a normal refusal.
Settings links use the app `id` query parameter; the previous bare query could
leave an unrelated previously selected app pane open. The automation waits for
the intended app name before reading or changing permission.

Run the main fixture with `bash tool/test_notifications.sh`. After the standard
Matrix test setup, run the fresh-denial case with
`dart tool/test_native_permission_denial.dart`.
The native-only fixture compiles the actual plugin into its own signed AppKit
host and does not replace the production notification delegate with a mock.
GUI fixtures take the same exclusive desktop lock and should run sequentially.
The lock-screen presentation check remains deferred at the user's request.
