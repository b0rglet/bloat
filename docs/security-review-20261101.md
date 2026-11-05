# Bloat security review — November 1, 2026

Remediation note: this report records the original alpha. Subsequent fixes,
regressions and the remaining private-signing/privacy limits are tracked in the
[implementation plan](implementation-plan.md#review-remediation-2026-11-01) and
[validation record](benchmarks/review-remediation-macos-arm64-20261101.json).

**Assessment: the reviewed alpha is not ready for sensitive conversations.**
Four independent agents started without conversation history and reviewed the
source. Their completed reviews covered cryptography/authentication, hostile
content/app privacy, native transport/lifecycle, and build/release integrity.
The coordinating reviewer checked the findings and independently reproduced the
three principal runtime defects. This is an AI-assisted code review, not an
external cryptographic audit or certification.

The earlier reliability soaks remain valid results for their workloads. They did
not test the adversarial security cases found here. The findings below were open
in this reviewed snapshot; this review itself did not change implementation files
or rebuild the alpha. Use the linked implementation plan for subsequent fixes
and current open findings.

## Reviewed snapshot and method

- Native ABI: 12; `dnix.lock` release: `7723cea20e94`.
- Verified original arm64 library SHA-256:
  `944dece19c38d1c39d98a38397aa73b0770d90560ef060921ec9e3ca8e533dca`.
- Reviewed alpha: `.tools/alpha/current/Bloat.app`; signing CDHash:
  `9069b15f4af203be530bf6f39a588eaf12260828`.
- No real accounts, messages or credentials were accessed. Runtime reproductions
  used disposable loopback servers and synthetic accounts. No GUI automation,
  production edits, GitHub operations or artifact uploads were involved.
- Reproductions used a test copy of the package's public Dart API with the
  verified production library. The only runtime-source adaptations replace native
  asset symbol resolution with explicit loading and obtain the same finalizer
  address through that lookup. Model decoding and other transport logic are
  unchanged. The original native hash was independently checked before reruns.
- One initial native-review worker ended before a final report; a fresh worker
  completed the replacement static review. The four completed reviewers all
  started cold. Findings were cross-checked after independent discovery.

Private reproduction scripts, integrity metadata and root rerun logs are under
`.tools/security-review-20261101/`. A reproduction result marked `passed` means
the vulnerable behavior was observed, not that the app passed security acceptance.

## Findings

| ID | Priority | Finding | Evidence |
| --- | --- | --- | --- |
| S1 | High | Per-message authenticity warnings are discarded | Forged plaintext reproduced through public API; UI omission confirmed in source |
| S2 | Medium | Login response can replace HTTPS with HTTP | TLS-to-HTTP loopback reproduction; remote URL acceptance established from source |
| S3 | Medium | Hostile timestamp poisons a conversation snapshot | Native API and Dart failure reproduced |
| S4 | Medium | Ambiguous sender names are displayed without disambiguation | Source-confirmed |
| S5 | Medium | Native verifier omits loader metadata and loads code before all checks | In-memory comparison counterexamples; execution order confirmed in source |
| S6 | Medium | Reconnect/retry can race with queue shutdown | Source-derived concurrency defect; no runtime reproduction |

### S1 — Missing authenticity warnings permit misleading forged messages

`packages/bloat_matrix/rust/src/api/session.rs:913` treats message bodies as
ordinary text. Its mapping at line 1046 drops the SDK's per-message shield and
encryption information. `api/types.rs:133` and the Dart message model do not
carry an equivalent field. `apps/bloat/lib/features/timeline/irc_message_row.dart:206`
therefore renders these messages normally while `features/rooms/room_sidebar.dart:144`
continues to show the room's encryption lock.

The pinned SDK explicitly returns a red `SentInClear` shield for plaintext in an
encrypted room (`vendor/matrix-sdk-ui/src/timeline/event_item/mod.rs:408–455`).
It also exposes warnings for changed verified identities and mismatched senders.
See the [SDK shield API](https://docs.rs/matrix-sdk-ui/0.19.1/matrix_sdk_ui/timeline/struct.EventTimelineItem.html#method.get_shield).

**Reproduction:** a disposable proxy inserted a nonexistent plaintext event
claiming dummy Bob as its sender. The public native/Dart API returned the forged
body and sender as ordinary `text`; the room remained `encrypted: true`.
The coordinator independently reran this successfully. The exact UI consequence
is established by the model and row-rendering source; no GUI was needed.

**Prerequisite and impact:** a malicious/compromised homeserver that supplies the
timeline can present apparent messages from a peer without that peer's Megolm
keys. An ordinary member can also send plaintext without a visible warning.
This is an authenticity/presentation failure; no Olm/Megolm primitive was broken.

**Required change:** preserve SDK-derived authenticity state in the app-safe wire
model and make failures visible in messages and relevant secondary surfaces.
Cover plaintext, verification changes, unknown devices and sender mismatches.
Keep cryptographic decisions in the SDK. A room-level lock must not be treated
as evidence that every displayed message is authenticated.

### S2 — Post-login homeserver changes bypass the transport policy

`session.rs:757–785` rejects remote plaintext HTTP, and line 909 validates the
homeserver after initial discovery. Password login subsequently calls the SDK
at lines 83–90 without constraining the successful login response's replacement
URL. Legacy SSO uses the same login machinery (`auth.rs:201–210`).

The SDK defaults `respect_login_well_known` to true
(`vendor/matrix-sdk/src/client/builder/mod.rs:165`). Its login-response handler
replaces the homeserver with any parsed URL (`client/mod.rs:1575–1580`) before
setting the authenticated session (`authentication/matrix/mod.rs:750`).

**Reproduction:** initial discovery/login used HTTPS with an explicitly trusted
disposable loopback CA. The login response selected HTTP. The returned session
reported an HTTP homeserver, and the fixture observed four authenticated HTTP
requests. The coordinator independently reproduced this. Tokens were not logged.

**Limit:** all runtime destinations were loopback. Acceptance of remote HTTP is
supported by the unrestricted URL assignment and absent enforcement, rather than
an external-network experiment. A controlled or misconfigured trusted login
response is required; an unrelated network observer cannot rewrite valid TLS.

**Impact:** on a remote HTTP destination, bearer tokens and other HTTP request
data would be exposed to network observers. Initial URL validation is insufficient.

**Required change:** enforce the destination policy before credentials can be
used at a replacement origin, including login responses and authentication
flows. A check only after SDK login completes may be too late for initialization
requests. Validate this with an HTTPS login response selecting a forbidden HTTP
destination, not only unit tests of the initial URL normalizer.

### S3 — One out-of-range event timestamp can prevent history from loading

`session.rs:1053` exports the event timestamp with an i64 cap. The app maps every
message with `DateTime.fromMillisecondsSinceEpoch` without a Dart-range check
(`apps/bloat/lib/core/native_backend.dart:683–685`). Failure of one element aborts
the snapshot mapping, becoming a generic conversation error at lines 757–762.

The SDK's normalized `TimelineEvent.timestamp()` initially appeared to protect
this path. Cross-checking disproved that assumption: the SDK UI consumes the raw
event and reads `origin_server_ts()` again
(`vendor/matrix-sdk-ui/src/timeline/controller/state_transaction.rs:741–844`).
The date-divider fallback does not repair the message's timestamp. Live, cached
initial history and focused contexts use this processing path.

**Reproduction:** a proxy supplied `9007199254740991` milliseconds. That exact
integer reached the public API, and Dart conversion raised `RangeError`.
`8640000000000000` is the accepted upper boundary. The coordinator independently
reproduced the native value and conversion failure.

**Prerequisite and impact:** a homeserver supplies an out-of-range timestamp;
ordinary client message content does not normally choose the outer timestamp.
A hostile event inside the visible window can poison the whole conversation
snapshot and recur when cached history is reopened. Whole-process termination,
memory corruption and data deletion were not demonstrated.

**Required change:** handle malformed timestamps defensively per item, preserving
the rest of the conversation. Test native wire values, live updates, cached
restores and event contexts; do not rely on a separate SDK timestamp helper.

### S4 — Sender-name collisions lack visible disambiguation

The SDK profile includes `display_name_ambiguous`, but `session.rs:961–967`
discards it. The app displays the raw name, or only the MXID localpart as a
fallback. `irc_message_row.dart:99–110` puts the full identity in a hover tooltip
while showing only the name. The small color palette is not a reliable identity
distinction. Notification name projection is similarly raw (`api/notifications.rs:82`).

**Prerequisite and impact:** a joined malicious member chooses a trusted member's
display name, or a colliding localpart on another homeserver. Messages can have
indistinguishable visible sender labels. With previews enabled, notifications do
not offer the hover identity either. This enables phishing/impersonation rather
than stealing the trusted participant's encryption keys. Confirmed from source;
no GUI collision test was performed.

**Required change:** preserve and act on ambiguity information, showing enough
stable identity to distinguish senders in the chat, threads, quotes, notifications
and accessibility labels. Do not rely on color or hovering to establish identity.

### S5 — Native-section comparison does not verify loader behavior

`packages/bloat_matrix/tool/audit_bundle.py:31–79` compares section bytes and
selected metadata. It excludes dependency load commands and important `__LINKEDIT`
payloads such as the exports trie. Line 109 calls `ctypes.CDLL` before the
dependency check at lines 116–120. That check accepts arbitrary `@rpath/` and
`@loader_path/` dependencies based on their prefix.

**Reproduced without execution:** changing a synthetic fixture's dependency load
command passed `compare_sections`. Changing one byte in the actual alpha's
exports-trie payload also passed it. Both were memory-only modifications; the
coordinator independently repeated both. No modified executable was saved or run.

**Prerequisite and impact:** control of a local build artifact and its ad hoc
signatures. The audit does not establish complete executable identity, and loading
before verifying loader metadata can expose the auditor to dependency constructors.
A complete malicious bundle passing the full audit was not demonstrated. This is
a local build/audit trust defect, not a remotely delivered Matrix-message exploit.
The actual alpha's observed dependencies were system libraries.

**Required change:** finish static verification before loading candidate code.
Verify loader-relevant commands, dependency identities, exports/fixups and their
payloads against the trusted source, allowing only justified framework embedding
changes. Add metadata counterexamples alongside the existing constant-change test.

### S6 — Queue enablement is not ordered against shutdown

`session.rs:595–601` cancels the session and disables its SDK queue. A successful
reconnect can concurrently win the `select!` at line 182 and re-enable the queue
at line 208. `retry_message` can await unwedge and enable its room queue at
lines 576–584 after shutdown has disabled it. There is no shared ordering guard.
The SDK checks the room enabled flag before starting subsequent requests and
wakes its sender when enabled (`vendor/matrix-sdk/src/send_queue/mod.rs:696,1232`).

**Evidence level:** source-derived race, not runtime-reproduced. This concerns
new send attempts after local shutdown, beyond already-running requests. The
package exposes shutdown independently of disposal. The app normally disposes
later (`native_backend.dart:910–916`), narrowing its exposure. Successful server
logout revokes credentials; this review does not establish that messages can be
delivered after completed server logout.

**Required change:** serialize lifecycle closure and queue enablement, including
reconnect/retry paths. Add deterministic scheduling regressions. A cancellation
check separated from enablement by an await is not sufficient ordering.

## Additional trust and release limitations

**Recipient-device policy needs an explicit security decision.** The app leaves
the SDK at `CollectStrategy::AllDevices`, which shares with normal unblacklisted
devices, including unsigned devices. The SDK describes this legacy mode as
discouraged and recommends an identity-based strategy. Bloat exposes own-device
verification/recovery but no comparable recipient-policy control. This is a
source-confirmed policy limitation, not a demonstrated new-device injection or
new cipher vulnerability. Review the confidentiality consequences before
sensitive use, expose meaningful errors/consent for compatibility exceptions,
and test device-list changes. [SDK policy documentation](https://docs.rs/matrix-sdk-crypto/0.19.1/src/matrix_sdk_crypto/session_manager/group_sessions/share_strategy.rs.html).

**Legacy SSO lacks per-attempt callback correlation.** `auth.rs:162–170` uses a
fixed callback and `state: None`; lines 201–210 accept a callback login token
without a per-attempt identifier. OAuth uses the SDK's state/PKCE path. The
[Matrix SSO specification](https://spec.matrix.org/latest/client-server-api/#client-login-via-sso)
recommends unique request correlation. The gap is source-confirmed, but actual
unsolicited callback delivery through an active macOS authentication session was
not tested; a remote login-CSRF exploit is not established. Add cross-attempt,
replay and wrong-correlation tests for the legacy flow.

**The current alpha is development-signed.** Actual inspection shows ad hoc
signing, no TeamIdentifier, no hardened-runtime flag, and
`com.apple.security.get-task-allow=true`. Sandbox, network-client and user-selected
file entitlements are also present. Xcode injected debugger access into the
generated Release entitlements even though the source Release file does not list
it. `project.pbxproj:596` selects ad hoc signing; base-entitlement injection and
hardening settings are not overridden. This is an observed local-debugging
limitation, not a proven remote compromise or arbitrary library injection into
Bloat. Debugger access has OS authorization/entitlement prerequisites. Check the
actual signed artifact when hardening Release, rather than only the source plist.
See [Apple debugger access](https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.security.cs.debugger)
and [hardened runtime](https://developer.apple.com/documentation/xcode/configuring-the-hardened-runtime).

**Logout retains local history/key material intentionally.** The active session
is revoked/removed, but encrypted stores and archived store keys remain. This is
disclosed in `apps/bloat/lib/app/desktop_shell.dart:194` and implemented in
`native_backend.dart:885–906`. Signing out is not secure erasure.

## Positive evidence and coverage limits

- No plaintext credential-storage fallback was found in the reviewed production
  paths. Store keys use `Random.secure`, session/store secrets use OS Keychain,
  and account directories receive mode `0700`.
- Workspace state uses authenticated AES-GCM with domain-separated HKDF and fresh
  nonces. SDK SQLite builders receive a store passphrase. No custom Olm/Megolm
  implementation or changed encryption source was found in the vendored SDK.
  This is source evidence, not a cryptographic proof or full library audit.
- Device SAS confirmation requires user action. Recovery delegates to the SDK,
  checks own verification/cross-signing, and does not silently replace an existing
  identity. Actual real-account verification/recovery was not exercised here.
- The ordinary FFI ownership paths are internally consistent on inspection:
  VM-owned reply buffers, failed-post reclamation, finalizers, acknowledgement and
  four-frame stream backpressure. No concrete use-after-free or arbitrary-callback
  defect was found. This does not establish race freedom or leak freedom.
- Chat HTML is not executed as web content. Media previews are opt-in and have
  encoded-size/dimension bounds. Downloads have streaming limits and disable
  redirects. Saving uses a native user-selected destination and strips remote
  filename paths. These are useful controls, not a complete decoder audit.
- Notifications/previews default off. When previews are off, the OS receives
  generic visible content, but room/event routing metadata still exists. With
  previews on, sender names and message text are sent to macOS.
- The source-build hook checks the complete original native library hash against
  `dnix.lock`, including cached bytes. Pinned Flutter/Rust tools and source
  provenance checks are useful build-integrity evidence; S5 limits the separate
  post-embedding audit's claim.
- Offline Cargo audit against the locally cached 1,395-advisory database reported
  no known vulnerable-version matches. Its local Git snapshot is dated October
  30, 2026; no GitHub fetch was made. It reports unmaintained dependencies
  `anymap2`, `basic-toml` and `derivative`; `anymap2` is in the native runtime graph.
  This does not cover every Dart/Flutter/Swift dependency or newer advisories.
  The [published SDK-crypto advisory](https://rustsec.org/advisories/RUSTSEC-2026-0318.html)
  is fixed in 0.19.0+, while this checkout uses 0.19.1.

The reviewers are separate AI contexts, not independent human audit firms. The
review did not exhaustively inspect the crypto libraries, OS, compiler, every
dependency, physical lock-screen behavior or adversarial browser interaction.
No live-account compromise, key extraction or arbitrary code execution was
attempted. Fixing these findings and passing the corresponding adversarial tests
would provide additional evidence; it would not create a blanket safety guarantee.

## Recommended remediation order

1. Preserve/display message authenticity and decide the recipient-device policy.
2. Enforce secure authentication destinations before authenticated requests.
3. Handle hostile timestamps and disambiguate sender identities.
4. Order send-queue shutdown against reconnect/retry and add deterministic tests.
5. Make native artifact verification static and complete before execution; harden
   and inspect the actual Release signing configuration.
6. Correlate legacy SSO attempts and repeat the independent review and adversarial
   tests against the changed code and rebuilt, hash-verified artifact.

Until then, use disposable accounts and non-sensitive data for development tests.
