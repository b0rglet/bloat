# Voice, video and screen sharing plan

A plan for native calls in Bloat, written on 2026-12-09 from `master` at
`b5a152c`. Nothing in it is shipped yet. Facts were checked against that tree,
the pinned dnix and nixpkgs sources, the LiveKit crates on crates.io and the
`matrix-js-sdk` 45.0.0 copy under `.tools/matrix-js-interop`; anything not
checked is marked **unverified**.

## Goal

Discord-quality voice, video and screen sharing that works with other Matrix
clients. Owner decisions (2026-12-09):

- **Native only.** No web view and no embedded Element Call. Media runs in the
  Rust core; the interface is Cupertino/Glass.
- **Open source, nothing paid.** No commercial licence, no paid SDK (for
  example no Krisp); open-source noise suppression instead.
- **Interoperable.** Calls work with Element X, Element Web and Element Call.
  When everyone is on Bloat, Bloat picks the best-performing option; other
  clients get a simple, always-decodable fallback.
- **macOS and iOS first**, tested only on this Mac and the iOS simulator,
  against local servers only. Windows, Linux and Android report calls as
  unavailable until their native implementations pass tests.
- **Defaults** (accepted for now): group rooms are drop-in voice rooms, direct
  messages ring, voice activity with optional push-to-talk, noise suppression
  on, camera off when joining, the MSC4426 "in a call" profile status off, and
  screen sharing shows a preview and asks for confirmation first.

## Protocol

Calls use MatrixRTC with a LiveKit SFU, as Element Call does. The legacy 1:1
`m.call.*` flow is not implemented; those events stay unsupported in the
timeline with an explanation.

| Piece | Format Bloat sends | Also read |
| --- | --- | --- |
| Membership | `org.matrix.msc3401.call.member` state event per device, with an MSC4140 delayed "leave" that Bloat keeps restarting, so a crashed client drops out | — (MSC4143 `org.matrix.msc4143.rtc.member` sticky events, MSC4354, are not read yet) |
| Transport | `livekit` focus from the homeserver's RTC transports (`Client::discover_rtc_transports`, well-known `org.matrix.msc4143.rtc_foci` or MSC4515) | — |
| Media token | Matrix OpenID token exchanged at the MatrixRTC authorization service (lk-jwt-service) for a LiveKit JWT | — |
| Media keys | Per-participant keys over Olm-encrypted to-device messages, as `ToDeviceKeyTransport` in `matrix-js-sdk` does; rotated when someone leaves | — |
| Ringing | MSC4075 `org.matrix.msc4075.rtc.notification`, decline with MSC4310 | legacy `org.matrix.msc4075.call.notify` |

`matrix-js-sdk` 45 sends state-event membership by default and reads both
membership forms ([`MatrixRTCSession.js`](../.tools/matrix-js-interop/node_modules/matrix-js-sdk/lib/matrixrtc/MatrixRTCSession.js)),
so state events are the compatible choice today. The exact key event type,
ratchet parameters and membership fields are taken from that implementation
and tested against it, not from memory:

- **Membership content** follows `makeMyMembership`: `application` `m.call`,
  empty `call_id`, `scope` `m.room`, `device_id`, `membershipID`, `expires`
  (4 hours from `created_ts`; ten minutes before it runs out the membership
  is sent again with another 4 hours, keeping `created_ts`, as
  `updateExpiryOnJoinedEvent` does), `m.call.intent`, `focus_active`
  (`livekit`/`multi_sfu`) and `foci_preferred` naming this homeserver's
  service exactly as it advertises it. Bloat adds `capabilities: ["dev.slopbot.bloat.media.v1"]`, which
  other clients ignore, so Bloat participants can recognise each other.
- **State key** `_@user:server_DEVICE_m.call`, without the underscore in
  MSC3757/MSC3779 room versions. A membership whose key names another user or
  device is ignored.
- **Delayed leave** (MSC4140): 8 seconds, restarted every 5 seconds, sent
  before the membership. It is used only when the server lists
  `org.matrix.msc4140` in `unstable_features`: the fixture's Tuwunel 1.9.4
  does not, and applies a "delayed" state event immediately. A server that
  refuses it still lets the device join, and Bloat keeps trying to schedule
  one, except when it refuses with `M_FORBIDDEN`: then the room does not let
  the user join calls, and joining fails with that reason. The restart runs
  on its own timer, so a slow membership send cannot let the leave fire. If
  the membership disappears while Bloat is in the call (the server sent the
  leave while the device slept), Bloat schedules a new leave and joins
  again, as `MembershipManager` does. The call ends, with a reason, when the user is no
  longer in the room or the room refuses the membership. Signing out and
  closing the account leave every call first, while the server still accepts
  the account's token.
- **Rooms**: encrypted rooms only for now. Bloat's media is always
  end-to-end encrypted, and keys go to devices the client follows, which it
  does for members of encrypted rooms. Element Call sends unencrypted media
  in unencrypted rooms; Bloat refuses to join those calls with a reason.
- **Media token**: `POST {livekit_service_url}/sfu/get` with `room`,
  `openid_token` and `device_id`. That route names the LiveKit participant
  `@user:server:DEVICE`, which Element Call uses for state-event memberships;
  the service's `/get_token` names participants by a hash and belongs to the
  sticky-event form.
- **Keys**: 16 random bytes, index 0–255, Olm-encrypted
  `io.element.call.encryption_keys` to-device messages, ignored when sent in
  the clear or from a device other than the one that encrypted them. A new key
  when anyone leaves, or when someone joins after the 10-second grace period;
  used locally 1 second after it has been sent to everyone it can reach, and
  by the next 5-second round at the latest, so a device that cannot be
  reached does not hold the switch up. Keys go only to devices
  their owner cross-signed, Bloat's room-key policy (Element shares call keys
  with every device in the call); a device the key could not reach is tried
  again after 5 seconds, doubling up to 5 minutes. Keys from devices not yet
  in the call are held for a minute, at most 4 per device and 256 in all.
- **LiveKit encryption** as Element Call's `MatrixKeyProvider`: per-participant
  keys, a 256-key ring, ratchet window 10, HKDF from the raw key with the
  default salt `LKFrameEncryptionKey`.
- **Power levels**: sending `org.matrix.msc3401.call.member` needs the room's
  state level (50) unless the room lowers it. Element's rooms set it to 0;
  Bloat's new group rooms do the same, and a refused join reports that the
  room does not let the user join calls. Direct messages give both people
  full power already.
- **Federation**: `multi_sfu` means each member publishes on its own
  homeserver's SFU and subscribers connect to every SFU in use. The first
  version connects to one SFU; calls across homeservers with different SFUs
  need several LiveKit connections (**not yet implemented**).

The vendored SDK already models room call state
(`RoomInfo::has_active_room_call`, `active_room_call_participants`, the call
intent consensus), decline events and RTC transport discovery; Bloat does not
use them yet. Its `experimental-widgets` driver is not needed and stays off.

## Media engine

[LiveKit's Rust SDK](https://github.com/livekit/rust-sdks) (`livekit` 0.13,
Apache-2.0) on top of LiveKit's WebRTC fork, release `m150` at
`webrtc-sdk/webrtc@a6e4448` (the revision `webrtc-sys` 0.4.0 expects). It
provides the jitter buffer, congestion control, echo cancellation,
simulcast/SVC, FlexFEC, Opus DTX/RED, frame encryption and the platform audio
device. This is the same class of engine Discord uses.

### Building WebRTC from source

`webrtc-sys` downloads a prebuilt WebRTC by default. Bloat never does: the
vendored, patched `webrtc-sys-build` has no download path and fails the build
unless a source-built library is recorded for the target.

1. **Sources in Nix.** Every git dependency of the WebRTC checkout is pinned by
   hash in [`webrtc/sources.json`](../packages/bloat_matrix/webrtc/sources.json)
   (the dependency list from nixpkgs' `gclient2nix`, with the macOS and iOS
   dependencies included). LiveKit's patches come from the hash-locked
   `webrtc-sys` crate. A pure derivation unpacks and patches the tree; GN is
   built at the revision WebRTC's DEPS names.
2. **Apple compile outside the sandbox.** As dnix does for the Rust library,
   [`webrtc/build-apple.sh`](../packages/bloat_matrix/webrtc/build-apple.sh)
   compiles with the pinned Xcode 27.2 (27B52) SDK and linker, using nixpkgs'
   LLVM 23 as the compiler (Chromium's flags need an upstream clang). The
   result (`libwebrtc.a`, headers, GN's define files, `LICENSE.md`) is added to
   the Nix store as a content-addressed path. Chromium's downloaded clang,
   sysroots and hooks are not used.
3. **Record and verify.** [`rust/webrtc-libraries.toml`](../packages/bloat_matrix/rust/webrtc-libraries.toml)
   names each target's store path, which the build reads; since the path is
   derived from the bytes, rebuilding and getting the same path is the
   verification (`dart tool/webrtc_apple.dart --verify`). The Rust library
   that links it is locked and verified in `dnix.lock` as before.

nixpkgs already builds the same fork (version 137) from source for macOS
(`livekit-libwebrtc`), which shows the approach works; its shared,
store-path-linked output is not suitable for an app bundle, so Bloat builds its
own static libraries.

Codec choices avoid anything that needs a patent licence from Bloat: the
software H.264/H.265 paths (`rtc_use_h264`, `rtc_use_h265`) are disabled.
Apple platforms use VideoToolbox's hardware H.264/HEVC through the OS; VP8,
VP9 and AV1 (libvpx, libaom, dav1d) and Opus are royalty-free.

### Bloat-to-Bloat and the fallback

- **Everyone** goes through the SFU, like Discord's voice servers. There is no
  separate peer-to-peer path to keep in sync.
- **Fallback for other clients:** VP8 camera video and Opus audio, which every
  WebRTC client decodes.
- **Between Bloat clients:** hardware-encoded video (VideoToolbox H.264/HEVC on
  Apple), higher frame rates and bitrates, screen sharing up to the source
  resolution at 60 fps, and Opus with RED and in-band FEC. The fallback copy is
  sent only when a participant needs it, using LiveKit "backup codecs". The
  Rust SDK does not implement backup codecs yet (checked in `livekit` 0.13
  `TrackPublishOptions`); Bloat adds that as a vendored patch, so until then
  Bloat publishes the fallback codec.
- **Audio:** WebRTC echo cancellation and gain control, plus RNNoise- or
  DeepFilterNet-class noise suppression (open source, on-device).

## Platform work (macOS and iOS)

- **Capture:** microphone through LiveKit's platform audio device; camera
  through AVFoundation; macOS screen and window capture through ScreenCaptureKit
  (macOS 12.3+, so the app's 12.0 floor gates screen sharing at runtime, and the
  system picker needs macOS 14). Frames stay as `CVPixelBuffer`s from capture to
  VideoToolbox.
- **Rendering:** remote video reaches Flutter as external textures. A small
  texture bridge in `desktop_services` hands `CVPixelBuffer`s to Flutter's
  texture registry; frames never cross into Dart.
- **Permissions:** usage descriptions and sandbox entitlements for microphone
  and camera (none are declared today), Screen Recording for macOS sharing. The
  app checks status without prompting and asks only from an explicit user
  action.
- **iOS:** audio session and background audio for an active call. Whole-screen
  sharing (a ReplayKit broadcast extension) and ringing while Bloat is closed
  (CallKit with PushKit) need a real device and signing, so they report
  unavailable until tested there.

## Interface

A call bar in the room header, an active-call indicator in the room list, the
call view (participant grid, speaking indicators, mute, camera, share, device
picker, leave), incoming-call ringing through notifications for direct
messages, and timeline items for call activity. Linux keeps one window, so a
later Linux call view lives inside the main window.

## Testing without prompts

Overnight and automated runs must never wait for a Keychain, password or
permission prompt.

- **Server:** disposable Tuwunel fixtures plus a loopback LiveKit server and
  MatrixRTC authorization service, started per test run with throwaway keys.
- **Media:** synthetic audio and video sources and a null audio device, so no
  test touches the real microphone, camera or screen.
- **Native tests** (Rust, against the local stack): join and leave, delayed
  leave after a killed client, key exchange and rotation, encrypted media
  round trip, codec negotiation including the fallback, reconnect, and
  latency/CPU measurements.
- **Interop:** `matrix-js-sdk`'s `MatrixRTCSession` in Node for membership and
  keys; Element Call in a headless browser with fake media for encrypted media.
- **App:** widget tests with fakes; desktop fixture runs use the existing
  ad-hoc-signed fixture identity and disposable Keychain namespaces.
- **iOS simulator:** permissions granted with `simctl privacy`; synthetic media.
- **Real devices:** checks with the real microphone, camera and screen first
  check permission without prompting and are recorded separately.

## Milestones

1. **WebRTC from source** for `aarch64-apple-darwin`, then the iOS simulator
   and device targets, wired into the dnix build through a vendored
   `webrtc-sys`.
2. **Local MatrixRTC stack** and fixture support for tests.
3. **Voice between Bloat clients** on macOS: membership, keys, encrypted Opus,
   mute, leave, crash recovery; native tests.
4. **Interop** with `matrix-js-sdk` and Element Call.
5. **Call interface** on macOS: join/leave, participants, devices, ringing.
6. **Camera video** with hardware encoding and the VP8 fallback.
7. **Screen sharing** on macOS with ScreenCaptureKit.
8. **iOS** voice and video in the simulator.
9. **Bloat-only quality:** backup codecs, higher rates, noise suppression,
   push-to-talk.

Each milestone is pushed to a temporary branch once its checks pass.

## Status (2026-12-11)

- **WebRTC from source:** done for all five Apple targets (macOS arm64 and
  x86_64, iOS device, and both simulators), recorded in
  [`webrtc-libraries.toml`](../packages/bloat_matrix/rust/webrtc-libraries.toml)
  from clean builds. Nothing in a result names its work directory, so
  `dart tool/webrtc_apple.dart --verify <target>` reproduces the recorded
  path. A target compiles in about ten minutes on this Mac after a six-minute
  source copy; the static library is 48 MB and the store path 462 MB with
  headers.
- **Local stack:** done (`tool/rtc_fixture.dart`, `tool/test_rtc_fixture.dart`).
- **Signalling and encrypted media in the core:** `RtcCall` (membership,
  delayed leave where supported, expiry extension, rejoining a lost
  membership, key exchange and rotation, LiveKit grant) and `CallMedia`
  (LiveKit room, Element Call-compatible encryption, audio publishing).
- **Voice calls in the core and ABI:** `CallSession` joins with the platform
  microphone and speakers (WebRTC's device module with echo cancellation,
  noise suppression and gain control), mutes by stopping capture, follows
  reconnects and reports one state; ABI 46 exposes it (operations 230–234)
  and the Dart package wraps it as `MatrixCall`. The device module is one per
  process, so one call at a time uses it: a join waits up to 10 seconds for
  another call to finish leaving (its membership removed, so a rejoin cannot
  be overwritten by the old leave), then fails with a reason. A join returns
  the call at once, connecting; leaving, signing out or closing the account
  stops it at any point without leaving a membership behind, and a join that
  fails ends the call with the reason. A join checks the
  app's microphone access first: refused access fails with where to allow
  it; while macOS is still asking, a refusal ends the call. Calls are refused
  in unencrypted rooms and on platforms without native calls (everything but
  macOS and iOS), each with a reason.
- **Call interface on macOS:** a call button in the conversation toolbar,
  and under the header either "N people in the call · Join" or the joined
  call: who is connected, a ring while speaking, a crossed microphone while
  muted, the microphone toggle and Leave. One call per account; joining
  another room's call leaves the current one. The app has the microphone
  and camera entitlements and usage text on macOS and iOS.
- **Camera video on macOS:** the camera toggle captures the default camera
  through AVFoundation at 720p30 as NV12 `CVPixelBuffer`s that go to WebRTC
  without a copy, published as VP8 with simulcast so every client decodes
  it. Off stops capture, so the camera light goes out. Remote video reaches
  a Flutter texture as VideoToolbox decoded it, or converted once to NV12
  from a pool when a software decoder made it; a stage above the
  conversation shows a tile per camera, this device's mirrored. Access is
  asked from the toggle the first time; a refusal says where to allow it. A
  camera that stops sending (taken by another app, or unplugged) is turned
  off with a notice saying so. A view that ends while its tile still shows,
  as after a reconnect gives a video a new track, asks for it again.
- **Desktop call controls** remain above the conversation when another room,
  account or narrow inspector covers the call. Select the room name to return.
  Mute, stop capture and leave remain available during reconnection.
- **Screen sharing on macOS:** the share button opens macOS's own picker
  (macOS 14 and later), which grants capture of only the picked window, app
  or display without the Screen Recording permission. ScreenCaptureKit
  captures it at up to 1080p30 as NV12 `CVPixelBuffer`s that go to WebRTC
  without a copy; the stage previews it on this device only, with Share and
  Cancel. Share stays disabled until the renderer reads a preview frame
  and the call is connected. Cancel works even if the preview fails.
  Only Share publishes it (VP8, no simulcast, sharpness over smoothness).
  While nothing on screen changes, the last frame is sent
  again every 250 ms, so new viewers see it. Stopping from macOS's menu bar,
  or closing every shared window, ends it with a notice. macOS offers Bloat
  as a place to share to only while a pick or capture is under way.
- **iOS:** the same call session runs on iOS: voice through WebRTC's iOS
  device module after the microphone check, and other people's camera and
  screen in a Flutter texture (the plugin's iOS target shares the macOS
  frame code). The phone header has a call button in encrypted rooms, and
  the call bar and stage sit under it; the header stays while this device
  is in the room's call. Turning the camera on fails with "Camera video is
  not available on iOS yet" and sharing the screen with "Screen sharing is
  not available on iOS yet" (it needs a ReplayKit extension), both before
  anything is asked. The native call tests pass in an iOS simulator with
  synthetic media; the iOS microphone path has not run, since the
  simulator's input is this Mac's microphone, behind a macOS prompt.
- **Tests:** `dart tool/run_native_call_tests.dart` proves two Bloat devices
  share membership and keys; that a tone reaches the other device only once
  the MatrixRTC key is applied; that two `CallSession`s see each other
  connect, speak, mute, unmute and leave; that a lost membership is sent
  again; and that matrix-js-sdk 45's own `MatrixRTCSession` and Bloat see
  each other's membership and decrypt each other's keys; and that a pushed
  camera reaches the other device, decrypted and decoded at its size and
  brightness, and this device's own view, both ending when the camera goes
  off; and that a pushed screen is previewed only on its own device, then
  reaches the other device once shared, and both views end when it stops.
  The tests push synthetic audio and video, so nothing opens the
  microphone, camera or picker.
- **Not started:** Bloat-only hardware codecs and higher screen rates, a
  call in the iOS app itself (the iOS microphone path), keeping a call
  going while Bloat is in the background on iOS (the audio background mode,
  and CallKit), the iOS camera and screen sharing, ringing in direct chats, push-to-talk, device selection,
  media interop with Element Call in a browser (its Chromium and app are
  downloaded and checked, waiting for approval to run), backup codecs,
  several SFUs per call, and a delayed-leave test on a server that supports
  MSC4140.

## Risks and open questions

- **Build cost.** Each Apple WebRTC target adds about 16 minutes (copy and
  compile) when its sources change, and every Rust change still relocks all
  eleven targets.
- **Compiler.** Chromium 150's build passes flags Apple clang 21 rejects
  (`-fno-lifetime-dse`, `-fsanitize-ignore-for-ubsan-feature=…`), so WebRTC
  compiles with the pinned nixpkgs LLVM 23 against Xcode's SDK; Xcode links.
- **Tuwunel 1.9.4** lacks MSC4140 delayed events, so crash recovery cannot be
  tested against the local stack; Synapse supports them but only runs on
  Linux in the pinned nixpkgs.
- **Backup codecs** need a patch to the LiveKit Rust SDK.
- **Format drift.** MatrixRTC MSCs are still changing; interop tests pin the
  behaviour of the `matrix-js-sdk` version tested.
