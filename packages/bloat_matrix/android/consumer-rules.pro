# The Rust library calls the vendored verifier's classes through JNI, which
# R8 cannot see, so keep them and their members unrenamed. This replaces
# upstream's proguard-rules.pro, whose -dontobfuscate would apply to the
# whole application.
-keep, includedescriptorclasses class org.rustls.platformverifier.** { *; }

# Kotlin calls initTls in the Rust library by its JNI name.
-keepclasseswithmembernames class dev.slopbot.bloat_matrix.BloatMatrixPlugin {
    native <methods>;
}
