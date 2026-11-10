# Bloat

A Flutter desktop Matrix chat client focused on responsive timelines, reliable
encrypted messaging, and good desktop controls.

Bloat is a private development prototype. Flutter provides the interface and
the Matrix Rust SDK handles sync, encryption, and persistence through an
asynchronous manual FFI. Native libraries are built from source using
the pinned dnix Nix library and verified against a local hash lock.

The desktop targets are macOS, Linux, and Windows. macOS is the provisional first
release target.

Start with the [documentation guide](docs/README.md) for current workflows,
reference material and historical records. The
[implementation plan](docs/implementation-plan.md) preserves architectural
guidance, acceptance targets and dated implementation decisions.

The repository uses a Pub workspace: `apps/bloat` contains the desktop app,
while `packages/bloat_matrix` contains the Dart API, Matrix Rust SDK, bindings,
and native asset build hook. App code does not import private bindings.

| Location | Responsibility |
| --- | --- |
| `apps/bloat` | Chat UI, account and notification policy, credential namespaces, drafts and quit decisions |
| `packages/bloat_matrix` | Matrix SDK ownership, crypto, sync, durable sends and the native transport/build |
| `packages/desktop_services` | Typed OS services: notifications, windows, files, clipboard, drops and browser authentication |
| `packages/glass` | Shared controls and visual materials, with an independent showcase |

The desktop plugin implements reusable macOS and Windows mechanics, plus GTK
window/focus and freedesktop notification services on Linux. Windows and Linux
x86_64/ARM64 have source-built Matrix hashes. Their remaining desktop acceptance
and unsupported services are recorded in the platform guides.
See the plugin's
[platform boundaries](packages/desktop_services/README.md#platform-boundaries)
before adding another platform.
The [Windows x86_64/ARM64 guide](docs/windows-support.md) describes the source
build, notifications, protected storage, installation and remaining native
acceptance checks.
The [Linux guide](docs/linux-support.md) covers notifications, process ownership,
fast quit, local checks and the remaining port work.

See [native builds and FFI](docs/native-ffi.md) for source-only build policy and
ownership, and [transport benchmarks](docs/transport-benchmarks.md) for the
measurement harness and historical baselines.

## Run locally

Install the [pinned toolchains](docs/development.md#toolchains-and-running),
including Nix and the required Xcode build on macOS. Native Rust libraries are
built, hash-checked and bundled automatically. macOS ARM64 is the validated
target. Windows and Linux have native hashes for both CPUs; see their guides for
runtime acceptance limits. Intel macOS still needs native hash generation.

```sh
flutter pub get --enforce-lockfile
dart tool/setup_macos_signing.dart
bash tool/run.sh -d macos
```

Configure local signing once for this checkout. It keeps a stable app identity
across rebuilds to avoid repeated Keychain approvals; macOS may still require
initial approval. See [local signing](docs/development.md#toolchains-and-running).

Project tooling is Dart-only; do not execute Python or create fixture Python
environments. `bash tool/check_tools.sh` runs the headless tooling regressions.
Run `bash tool/check.sh --headless` for the complete local analysis, unit,
native state, SDK patch and tooling checks without desktop interaction. See the
[repository workflow](docs/development.md#repository-workflow) for a fresh checkout
and the files that must stay under version control.
The local Matrix fixture uses source-built Rust Tuwunel:

```sh
dart tool/setup_tuwunel.dart
bash tool/test_matrix.sh
```

Setup verifies the pinned source hash and builds its locked Cargo graph. See the
[real Matrix test guide](docs/development.md#real-encrypted-matrix-probe) for
fixture scope, integration commands and validation records.

To explore the interface with local fixture conversations and no account:

```sh
bash tool/run.sh -d macos --dart-define=BLOAT_PREVIEW=true
```

The prototype supports password and browser login, classic sync, encrypted DMs,
room invitations and joining/leaving, encrypted text messaging, queued-send retry, and secure session restoration.
Use the sidebar's person-plus **Add account** button to sign in to another account.
All accounts stay connected; **Appearance → Conversation list** switches between
grouped and combined lists. Shared rooms keep separate account-labelled entries.
Appearance and layout are shared, while notification preferences and room mutes
belong to each account. See [multiple accounts](docs/development.md#multiple-accounts)
for storage, recovery and validation details.

The macOS **Bloat → Settings…** menu and **⌘,** open a separate Settings window;
repeating the action brings that window forward. Windows and Linux use **Ctrl+,**
and an in-app panel. Appearance and Accounts share Settings, and the sidebar
controls open the relevant section. Appearance is available before signing in.
The Accounts section provides device verification, existing-key recovery,
recovery setup, media storage controls and a device list. Other devices
can be signed out with confirmation and password authentication when the server
offers it; this session is protected from that action. Drafts, the selected room,
and column widths restore on restart. Per-room message positions also restore, loading
earlier pages when needed within the bounded recent-message window. Message links,
reply quotes and notification clicks can open an older event directly. The local
preview uses no network and keeps its drafts in memory.

Use the compose menu above the conversation list to start an encrypted DM (⌘N)
or join by room alias, ID, or Matrix link. Incoming invitations appear in the
sidebar; select one to accept or decline. Room details includes Leave room,
with confirmation before discarding its draft. Queued messages must finish
sending before leaving.

Use the conversation's Search control or ⌘/Ctrl F to search cached text in the
current room, the account's rooms or all accounts. Coverage and limits are shown, results follow edits
and redactions, and search creates no separate plaintext index. Storage can
remove downloaded media while keeping keys, cached messages, drafts and queued
uploads.

The macOS layout uses compact system typography, flat navigation and toolbars,
and Glass controls above a solid IRC timeline. Five palettes and accessibility
preferences are available in Appearance. Native-window previews and design
notes are in the [development guide](docs/development.md#native-macos-layout).

On macOS, enable notifications in Account settings. Bloat uses Notification
Center, respects Matrix mute rules and macOS Focus, hides names and previews by
default, and opens the conversation when a notification is clicked. Right-click
a room to Mute or Unmute its notifications; the setting syncs across Matrix
devices and messages continue to arrive. Closing
the window keeps sync running; use Quit (⌘Q) to stop the app and notifications.
Hiding previews hides visible content; the OS still retains routing identifiers
needed to open and deduplicate notifications.
Bursts replace the latest alert for each conversation; thread replies keep a
separate alert from the main room, so viewing the room does not hide unseen replies.
Browser login uses the system authentication browser. OAuth servers that require
pre-registration need a client ID in Advanced browser settings. See
[provider validation](docs/development.md#event-navigation-and-real-provider-validation-2026-10-30)
for fixture commands and the scope of historical authentication results.
The [macOS notification acceptance record](docs/macos-notification-acceptance.md)
tracks verified real banners, Focus and system notification actions, plus remaining OS checks.

Attach images/files with the paperclip, file drop, or Command-V. Review the
selection and press **Send attachments**; queued uploads survive restart and
support retry/cancel through message actions.
Image previews load on request, and **Save…** uses the native save dialog.
See [attachment behavior and limits](docs/encrypted-attachments.md) and the
[shared desktop services package assessment](docs/desktop-services-assessment.md).
Native OS mechanics now live in the private
[desktop_services plugin](packages/desktop_services/README.md); Bloat retains
its Matrix notification rules, unread tracking and preferences.

Messages use a compact IRC layout. Drag the divider between names and messages
to resize the username column; double-click it to reset. The width is shared
across conversations. On macOS, lists use fading Apple-style scrollbars,
trackpad momentum, and elastic edges.
The message you are reading stays anchored through pagination, incoming messages,
edits, decryption, and resizing; new messages are followed automatically at the
live end.

Right-click a message or use its **…** button for replies, editing your own text,
reactions, copying and confirmed removal. Replies show a compact quote; edits
keep the same row. Click a quote to open its original event. Use **Open message
link…** in the **+** menu or **⌘/Ctrl L** for a Matrix message URL, and **Latest
messages** to leave historical context. Escape cancels reply/edit mode and restores the ordinary
draft after editing. Queued sends and changes expose retry/cancel actions;
failed removals can be cancelled before trying removal again.

The [Glass package and standalone showcase](packages/glass/README.md) supplies
Apple-inspired controls, with Light, Dark, dusky One Dark Vivid, terminal Green,
and Orange themes. Green and Orange use black chat backgrounds with distinct
opaque panels and headers; Orange pairs
`#FF6600` accents with `#4C4C4C` secondary chrome. Bloat uses its controls and bounded
sidebar/header/composer materials while keeping the IRC timeline solid. Open
**Appearance** in the sidebar to choose a palette, message text size, compact or
comfortable spacing, Enter or ⌘/Ctrl Enter to send, and reduced transparency/motion.
Message timestamps show the local date and seconds in 24-hour time by default.
Appearance also lets you hide dates or seconds and choose 12-hour or System time.
Shared appearance and layout preferences use OS-protected storage. Unfinished
replies and edits restore beside ordinary drafts from each account's encrypted
workspace; sending waits for the SDK to reload
and validate the original message. To review the showcase:

```sh
cd packages/glass/example
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer flutter run -d macos
```

Unread indicators follow the messages actually viewed in a focused conversation,
including reading older history. Offline progress and unread gaps survive
restart. Other users' public read receipts appear beside messages; sharing your
own is optional in Account settings and off by default. Use the conversation's
Read status menu to mark it unread for later.

Encrypted sending requires a verified device. Recover an existing identity or
set up recovery in Account settings. Bloat shares new room keys only with devices
signed by their owner's identity; recipients without a cross-signing identity
cannot receive those keys. Message warnings describe the SDK's authenticity
status, independently of the room's encryption setting.

Local release builds use ad-hoc signing with hardened runtime and a disclosed
library-validation exception. Distribution signing and notarization remain a
separate gate; see the [review decisions](docs/implementation-plan.md#remediation-decisions-and-limits).

See [development and validation](docs/development.md) for checks, current limits,
and the disposable local Matrix test server. All work stays local; repository
changes on the private `git.cypherstack.com/slop9000/bloat` repository require
explicit authorization. The sole remote is
`ssh://git@git.cypherstack.com:222/slop9000/bloat.git`, and the default branch is
`master`.

Joined Spaces stay grouped by account in the left rail and filter conversations,
including joined subspaces. **All conversations** clears the Space filter.
The message menu opens text threads; existing thread roots show a reply count.
Room and thread drafts/scroll positions are independent, and viewing a thread
preserves unread gaps in the main conversation. Incoming verification from your
other devices appears beside Account settings for explicit acceptance/rejection.

Room details now includes searchable members and permission-aware name/topic and
invitation controls. Type `@` in the composer for member completion (arrows,
Tab/Enter, Escape); selected IDs become explicit Matrix user mentions. The
compose menu also creates private encrypted rooms. These features use the SDK
and its durable send queue through the package-owned native interface.

For interactive local testing, run `bash tool/matrix_server.sh serve`. It starts
an unfederated server at `http://127.0.0.1:8008`, creates `@alice:bloat.dev` and
`@bob:bloat.dev`, and prepares an encrypted room. Passwords and recovery keys
stay in OS credential storage; retrieve them in your own terminal with
`bash tool/matrix_server.sh password alice` or
`bash tool/matrix_server.sh recovery-key alice`. Use the `status` and `stop`
commands to manage it; restarting retains the accounts and data.

The [Matrix test guide](docs/development.md#real-encrypted-matrix-probe) covers
headless and desktop suites. Tests use disposable servers, private credential
namespaces, and isolated application data.

Bloat's original code is licensed under [MIT](LICENSE). Third-party code and
assets retain their own licenses; see [third-party notices](THIRD_PARTY_NOTICES.txt)
and **About Bloat → Licenses** in the app. The pane also lets you save the bundled
source for MPL-covered dependencies, including our changes, without signing in
or accessing this repository. See [maintaining the notices](docs/development.md#licensing).
