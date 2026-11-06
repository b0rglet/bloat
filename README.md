# Bloat

A Flutter desktop Matrix chat client focused on responsive timelines, reliable
encrypted messaging, and good desktop controls.

Bloat is a private development prototype. Flutter provides the interface and
the Matrix Rust SDK handles sync, encryption, and persistence through an
asynchronous manual FFI. Native libraries are built from source using
the pinned dnix Nix library and verified against a local hash lock.

The desktop targets are macOS, Linux, and Windows. macOS is the provisional first
release target.

See the [implementation plan](docs/implementation-plan.md) for scope, architecture,
performance targets, milestones, and the first implementation tasks.

The repository uses a Pub workspace: `apps/bloat` contains the desktop app,
while `packages/bloat_matrix` contains the Dart API, Matrix Rust SDK, bindings,
and native asset build hook. App code does not import private bindings.

| Location | Responsibility |
| --- | --- |
| `apps/bloat` | Chat UI, account and notification policy, credential namespaces, drafts and quit decisions |
| `packages/bloat_matrix` | Matrix SDK ownership, crypto, sync, durable sends and the native transport/build |
| `packages/desktop_services` | Typed OS services: notifications, windows, files, clipboard, drops and browser authentication |
| `packages/glass` | Shared controls and visual materials, with an independent showcase |

The desktop plugin already isolates reusable macOS mechanics. Windows and Linux
runner scaffolds exist; their OS services and real OS acceptance remain pending.
Windows x86_64 and ARM64 now have source-built, reproduced native DLL hashes.
See the plugin's
[platform boundaries](packages/desktop_services/README.md#platform-boundaries)
before adding another platform.
The [Windows x86_64/ARM64 WIP](docs/windows-support.md) inventories the native
gaps, source-build path, notification activation and storage findings, with
implementation stages and Windows-only acceptance gates.

See [native builds and FFI](docs/native-ffi.md) for source-only build policy and
ownership, and [transport benchmarks](docs/transport-benchmarks.md) for the
measurement harness and historical baselines.

## Run locally

The pinned toolchains are Flutter 3.47.2 (Dart 3.13.2) and Rust 1.99.1. macOS
requires Nix and exactly Xcode 27.0 (27A266a). Native Rust libraries are built,
hash-checked and bundled automatically. macOS ARM64 is the validated target;
other desktop targets still need native hashes and platform testing.

```sh
flutter pub get --enforce-lockfile
bash tool/run.sh -d macos
```

Project tooling is Dart-only; do not execute Python or create fixture Python
environments. `bash tool/check_tools.sh` runs the headless tooling regressions.
Run `bash tool/check.sh --headless` for the complete local analysis, unit,
native state, SDK patch and tooling checks without desktop interaction. See the
[repository workflow](docs/development.md#repository-workflow) for a fresh checkout
and the files that must stay under version control.
The local Matrix fixture is source-built Rust **Tuwunel 1.9.4**:

```sh
dart tool/setup_tuwunel.dart
bash tool/test_matrix.sh
```

Setup verifies the pinned source hash and builds its locked Cargo graph. The
tooling migration preserves historical benchmark records. Fresh headless
validation is recorded in [the migration results](docs/benchmarks/dart-tooling-migration-macos-arm64-20261103.json). See the
[migration and validation commands](docs/development.md#dart-only-tooling-migration-2026-11-03).

To explore the interface with local fixture conversations and no account:

```sh
bash tool/run.sh -d macos --dart-define=BLOAT_PREVIEW=true
```

The prototype supports password and browser login, classic sync, encrypted DMs,
room invitations and joining/leaving, encrypted text messaging, queued-send retry, and secure session restoration.
Account settings (sidebar gear or ⌘,) provides device verification, existing-key
recovery, recovery setup, media storage controls and a device list. Other devices
can be signed out with confirmation and password authentication when the server
offers it; this session is protected from that action. Drafts, the selected room, and column widths restore
from encrypted local storage. Per-room message positions also restore, loading
earlier pages when needed within the current 500-message window. Message links,
reply quotes and notification clicks can open an older event directly. The local
preview uses no network and keeps its drafts in memory.

Use the compose menu above the conversation list to start an encrypted DM (⌘N)
or join by room alias, ID, or Matrix link. Incoming invitations appear in the
sidebar; select one to accept or decline. Room details includes Leave room,
with confirmation before discarding its draft. Queued messages must finish
sending before leaving.

Use the conversation's Search control or ⌘/Ctrl F to search cached text in the
current room or all rooms. Coverage and limits are shown, results follow edits
and redactions, and search creates no separate plaintext index. Storage can
remove downloaded media while keeping keys, cached messages, drafts and queued
uploads.

The macOS layout uses compact system typography, flat navigation and toolbars,
and Glass controls above a solid IRC timeline. Five palettes and accessibility
preferences are available in Appearance. Native-window previews and design
notes are in the [development guide](docs/development.md#native-macos-layout).

On macOS, enable notifications in Account settings. Bloat uses Notification
Center, respects Matrix mute rules and macOS Focus, hides names and previews by
default, and opens the conversation when a notification is clicked. Closing
the window keeps sync running; use Quit (⌘Q) to stop the app and notifications.
Hiding previews hides visible content; the OS still retains routing identifiers
needed to open and deduplicate notifications.
Bursts replace the latest alert for each conversation; thread replies keep a
separate alert from the main room, so viewing the room does not hide unseen replies.
Browser login uses the system authentication browser. OAuth servers that require
pre-registration need a client ID in Advanced browser settings. Historical
Keycloak/Synapse and delegated MAS results remain recorded in development
status. Current auth tooling uses Tuwunel's issuer with Keycloak or MAS upstream;
the former direct MAS/Synapse topology is retired. Its Dart replacements require
fresh validation before inheriting those historical acceptance claims.
The [macOS notification acceptance record](docs/macos-notification-acceptance.md)
tracks verified real banners, Focus and system notification actions, plus remaining OS checks.

Attach images/files with the paperclip, file drop, or Command-V. Review the
selection and press **Send attachments**; queued uploads survive restart and
support retry/cancel through message actions. Files are limited to 16 MiB each.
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
Real-account preferences persist in the encrypted workspace. Unfinished replies
and edits restore beside ordinary drafts; sending waits for the SDK to reload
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

Joined Spaces filter conversations from the sidebar, including joined subspaces.
The message menu opens text threads; existing thread roots show a reply count.
Room and thread drafts/scroll positions are independent, and viewing a thread
preserves unread gaps in the main conversation. Incoming verification from your
other devices appears beside Account settings for explicit acceptance/rejection.

Room details now includes searchable members and permission-aware name/topic and
invitation controls. Type `@` in the composer for member completion (arrows,
Tab/Enter, Escape); selected IDs become explicit Matrix user mentions. The
compose menu also creates private encrypted rooms. These features use the SDK
and its durable send queue through the private manual ABI v15.

For interactive local testing, run `bash tool/matrix_server.sh serve`. It starts
an unfederated server at `http://127.0.0.1:8008`, creates `@alice:bloat.dev` and
`@bob:bloat.dev`, and prepares an encrypted room. Passwords and recovery keys
stay in OS credential storage; retrieve them in your own terminal with
`bash tool/matrix_server.sh password alice` or
`bash tool/matrix_server.sh recovery-key alice`. Use the `status` and `stop`
commands to manage it; restarting retains the accounts and data.

Run `bash tool/test_matrix.sh` for encrypted-core and process-crash tests,
`bash tool/test_matrix.sh desktop` for macOS application integration tests, or
`bash tool/test_matrix.sh all` for both plus unit checks. Tests use disposable
servers, private credential namespaces, and isolated application data.

Bloat's original code is licensed under [MIT](LICENSE). Third-party code and
assets retain their own licenses; see [third-party notices](THIRD_PARTY_NOTICES.txt)
and **About Bloat → Licenses** in the app. The pane also lets you save the bundled
source for MPL-covered dependencies, including our changes, without signing in
or accessing this repository. See [maintaining the notices](docs/development.md#licensing).
