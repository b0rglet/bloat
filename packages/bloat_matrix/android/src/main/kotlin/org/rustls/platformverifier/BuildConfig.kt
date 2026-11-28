package org.rustls.platformverifier

/**
 * Stands in for the BuildConfig that upstream's own Gradle module generates
 * for the vendored CertificateVerifier.kt. Bloat compiles that file unchanged
 * inside this module, whose BuildConfig lives in another package.
 *
 * TEST must stay false: when it is true, test code in CertificateVerifier can
 * add mock root certificates.
 */
internal object BuildConfig {
    const val TEST = false
}
