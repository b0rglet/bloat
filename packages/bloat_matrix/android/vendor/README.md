# Vendored Android sources

Files under this directory come unchanged from their upstream projects. Do
not edit them; change Bloat's own build files instead.

## rustls-platform-verifier

`rustls-platform-verifier/` is the module `android/rustls-platform-verifier`
of <https://github.com/rustls/rustls-platform-verifier> at commit
`252e25161a91af476cbea620e29d277592d27ec7` (Release 0.7.1), added as a squashed
git subtree. Both locked crates, `rustls-platform-verifier` 0.7.1 and
`rustls-platform-verifier-android` 0.2.0, name that commit in their published
`.cargo_vcs_info.json`.

The Rust verifier calls its Kotlin class
`org.rustls.platformverifier.CertificateVerifier` through JNI. The class has
Android's trust store and validator check a server's certificate chain, then
checks revocation for public roots with soft failure. The server name is
checked in Rust.

### Verify

The vendored tree must equal upstream's module tree,
`1689b5a8b704b6320994e466d28a9249e268dd3c`:

```sh
git fetch https://github.com/rustls/rustls-platform-verifier 252e25161a91af476cbea620e29d277592d27ec7
git rev-parse FETCH_HEAD:android/rustls-platform-verifier
git rev-parse HEAD:packages/bloat_matrix/android/vendor/rustls-platform-verifier
```

The `git-subtree-split` hash in the squash commit depends on how much upstream
history was fetched when the module was split, so compare tree hashes, not
that commit hash.

### Update

When `Cargo.lock` moves to another `rustls-platform-verifier-android`
version, read the commit from that crate's `.cargo_vcs_info.json`, split the
module out of a clone of upstream at that commit, and merge it as a squash:

```sh
git subtree split --prefix=android/rustls-platform-verifier <commit>
git subtree merge --squash \
  --prefix=packages/bloat_matrix/android/vendor/rustls-platform-verifier \
  <split-commit>
```

Then update the tree hash and commit above, the licence supplements in
`licenses/native/supplements.json`, and review the Kotlin and resource
changes.

### How Bloat builds it

`../build.gradle.kts`, the bloat_matrix Android module, compiles the vendored
`src/main/java` and `src/main/res` together with Bloat's own sources:

- `../src/main/kotlin/org/rustls/platformverifier/BuildConfig.kt` stands in for
  the `BuildConfig` that upstream's Gradle module generates, with `TEST`
  false. The class reads `BuildConfig.TEST`; when it is true, test code can add
  mock root certificates.
- The vendored `build.gradle` (SDK 33, ktlint and a `cargo ndk` test task) and
  `proguard-rules.pro` are not used: its `-dontobfuscate` would apply to the
  whole application. `../consumer-rules.pro` keeps
  `org.rustls.platformverifier.**` instead.
- The vendored `src/main/AndroidManifest.xml` is not merged. It would add an
  application-wide network security config,
  `res/xml/network_security_config.xml`, which forbids cleartext HTTP except
  to 376 certificate revocation hosts that Android's revocation check may
  fetch over HTTP, and changes no trust anchors or pins. That config would
  apply to Java, Kotlin and Dart HTTP clients, not to the Rust library's own
  sockets. Its resource is compiled, so the application can adopt it; it has
  not yet. Without it, revocation checks that need cleartext HTTP fail softly.
- `src/androidTest` needs a test build of the Rust crate and is not built.

`../src/main/kotlin/dev/slopbot/bloat_matrix/BloatMatrixPlugin.kt` loads the
library and calls its `initTls` entry point (`../../rust/src/android.rs`) once,
when Flutter attaches the plugin and before Dart starts.

### Licence

MIT OR Apache-2.0, Copyright (c) 2022 1Password. The in-app notices carry
upstream's `LICENSE-MIT` and `LICENSE-APACHE` from the same commit through the
native inventory entry for `rustls-platform-verifier-android` 0.2.0.
