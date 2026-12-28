# Bloat architecture

Bloat is a Flutter desktop and iOS app with the Matrix Rust SDK running in the same
process. Dart owns the interface and application policy. Rust owns Matrix
protocol state, encryption, sync and durable sending.

## Workspace components

```mermaid
flowchart TB
    App["Bloat app<br/>Views, controllers and account policy"]
    Glass["Glass<br/>Controls and visual materials"]
    Desktop["desktop_services<br/>Typed OS services"]
    OS["Desktop OS"]
    subgraph Matrix["bloat_matrix"]
        API["Public Dart API"]
        Rust["Rust adapter + Matrix SDK<br/>Tokio async runtime"]
        API <-->|"Manual C ABI and VM ports"| Rust
    end
    Server["Matrix homeserver"]

    App -->|"Uses controls"| Glass
    App <-->|"OS requests and events"| Desktop
    App --> Fold["fold_layout<br/>Fold and camera layout"]
    Desktop <--> OS
    App <-->|"Typed commands and state"| API
    Rust <-->|"Matrix API"| Server
```

| Component | Responsibility and starting point |
| --- | --- |
| [`apps/bloat`](../apps/bloat/) | Screens, account lifetimes, navigation, drafts, read/notification policy and app-specific native runners. Start at [`BloatApp`](../apps/bloat/lib/app/bloat_app.dart). |
| [`packages/bloat_matrix`](../packages/bloat_matrix/README.md) | Public Dart models/API, private FFI, Rust SDK integration and native builds. [`NativeBackend`](../apps/bloat/lib/core/native_backend.dart) adapts it to the app. |
| [`packages/desktop_services`](../packages/desktop_services/README.md) | OS notifications, windows, files, browser authentication and macOS spelling, including secure storage on macOS, Windows and Linux. Account and notification policy stays in Bloat. |
| [`fold_layout`](https://github.com/b0rglet/fold_layout) | External package, pinned by commit in the app's `pubspec.yaml`. Layout around folds and cameras: panes, clear areas and bar placement. |
| [`packages/glass`](../packages/glass/README.md) | Matrix-independent controls, themes and materials, with a standalone showcase. Bloat uses Glass/Cupertino chrome around solid message surfaces. |

Widgets consume [app models](../apps/bloat/lib/core/models.dart) and
[`ChatController`](../apps/bloat/lib/core/chat_controller.dart) listenables.
[`ChatBackend`](../apps/bloat/lib/core/chat_backend.dart) and small capability
interfaces define available operations; `NativeBackend` and its
[model adapters](../apps/bloat/lib/core/native_model_adapters.dart) translate
package values into app values. SDK objects and raw Matrix events stay out of
widgets. [`PreviewBackend`](../apps/bloat/lib/core/preview_backend.dart) uses the
same app contract for local fixture conversations.

## Accounts outlive their views

```mermaid
flowchart TB
    App["BloatApp"]
    Shared["Shared navigation, appearance<br/>and notification routing"]
    A["ConnectedAccount A<br/>Controller, backend and SDK client"]
    B["ConnectedAccount B<br/>Independent state and storage"]
    Room["Room pane"]
    Thread["Thread pane<br/>Separate timeline view"]

    App --> Shared
    App --> A
    App --> B
    A --> Room
    A --> Thread
```

Accounts restore independently and remain connected when the user switches
between them. [`AccountNavigation`](../apps/bloat/lib/core/account_navigation.dart)
selects account-scoped rooms and Spaces; each
[`ConnectedAccount`](../apps/bloat/lib/app/connected_account.dart) retains its
controller and read/notification coordinators.

On macOS, `BloatApp` also owns the main and Settings views above a
[`ViewCollection`](../apps/bloat/lib/platform/macos_app_windows.dart). They share
one engine and the existing accounts, but have separate navigators. Native
services bind to explicit Flutter view IDs; conversation focus and notifications
stay attached to the main window. See [Settings window behavior](development.md#multiple-accounts)
for closing, reopening and the experimental Flutter adapter.

Room and thread controllers share
[`ChatAccountState`](../apps/bloat/lib/core/chat_account_state.dart), with drafts
keyed by conversation. Their timeline subscriptions, scroll positions and read
exposure remain separate. A thread's native view shares the account's SDK client,
single classic-sync loop, crypto and send queue. Closing the view only releases
its presentation resources.

One [`NotificationRouter`](../apps/bloat/lib/core/notification_router.dart) handles
OS activations and the combined badge. Per-account coordinators apply notification
preferences and track what the user actually viewed in a focused conversation.

## How a message moves

```mermaid
sequenceDiagram
    participant UI as Composer / timeline
    participant C as ChatController
    participant B as NativeBackend
    participant P as bloat_matrix bridge
    participant S as Rust adapter / SDK
    participant H as Homeserver

    UI->>C: Send message
    C->>B: sendText
    B->>P: Typed Dart command
    P->>S: Async native operation
    S->>S: Persist in SDK send queue
    S-->>P: Local echo / pending state
    P-->>B: Decoded timeline snapshot
    B-->>C: App models
    C-->>UI: Show pending message
    S->>H: Encrypt and send when possible
    H-->>S: Response and subsequent sync
    S-->>P: Updated timeline state
    P-->>B: Decoded snapshot
    B-->>C: Updated app models
    C-->>UI: Refresh message state
```

A successful send call means the message was queued locally; network completion
is asynchronous. Retry/cancel, attachments and poll operations also use the SDK's
durable queue. Incoming events follow the same SDK-to-view update path.

Commands return `Future`s; updates arrive as bounded, cancellable `Stream`s.
Native I/O runs on Tokio. The [transport](../packages/bloat_matrix/lib/src/ffi/transport.dart)
uses VM-owned reply buffers and acknowledgements to limit outstanding updates.
Subscription generations prevent old room updates from replacing the current view.

## Where state lives

| State | Owner and storage |
| --- | --- |
| Session credentials, account catalog and store secrets | App [`AccountRegistry`](../apps/bloat/lib/platform/account_registry.dart) / [`SessionVault`](../apps/bloat/lib/platform/session_vault.dart), in OS-protected storage. |
| Crypto, sync state, events, media and queued sends | Matrix SDK's encrypted SQLite stores, separate for each account. |
| Drafts, unfinished replies/edits, scroll positions and read progress | App [`WorkspaceStore`](../apps/bloat/lib/platform/workspace_store.dart), an encrypted file per account. |
| Shared appearance, column widths and account/Space selection | [`AppPreferencesStore`](../apps/bloat/lib/platform/app_preferences.dart), in OS-protected storage. |

[`PreferencesWriter`](../apps/bloat/lib/app/preferences_writer.dart) owns debounce,
serialized preference writes and retryable save warnings. Its checked flush
includes snapshots received during a write; it outlives individual Settings
views and account selections. `BloatApp` chooses the state to persist without
also managing the write queue.

Windows and Linux share the plugin's portable notification admission gate;
their OS delivery adapters remain separate. The Linux runner owns application
identity, preference format and the fast-quit deadline, while the plugin owns
reusable GTK/GIO mechanics and the process lease. See the
[Linux guide](linux-support.md) for implementation and acceptance limits.

Flutter renders a [window of rows](../apps/bloat/lib/features/timeline/windowed_timeline.dart)
from bounded presentation snapshots. Rust retains a small cache of SDK timelines
for quick revisits. Cached search reads the SDK event cache; it does not maintain
a separate plaintext history database.

[`QuitCoordinator`](../apps/bloat/lib/app/quit_coordinator.dart) prepares local
saves across accounts concurrently. On macOS and Linux, explicit user quit has
a bounded deadline and does not wait for network delivery. Windows has no
native quit deadline: closing is always checked, waits for pending sends, and
offers retry, keep-open or discard when a save fails. Sign-out and orderly
native teardown have separate checked persistence paths; see the
[lifecycle guide](development.md#quit-latency-2026-11-05) and the
[Windows guide](windows-support.md).

Native libraries are built from pinned dnix sources and hash-verified. Changes
to the native contract require matching Dart/Rust wire definitions and lifecycle
checks; the [native build and ABI guide](native-ffi.md) is the detailed reference.
