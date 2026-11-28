//! Android-only startup. The bloat_matrix plugin's Kotlin class calls this
//! once per process, before Dart starts any Matrix networking.
//!
//! On Android the platform TLS verifier reaches Android's trust store through
//! the JVM, so it needs the Java VM and the application context. Without them
//! every certificate check fails.

use jni::EnvUnowned;
use jni::errors::ThrowRuntimeExAndDefault;
use jni::objects::{JClass, JObject};

/// `dev.slopbot.bloat_matrix.BloatMatrixPlugin.initTls(Context)`.
///
/// A failure is thrown to Kotlin as a `RuntimeException`, so a missing
/// verifier stops startup instead of failing every connection later.
#[allow(non_snake_case)]
#[unsafe(no_mangle)]
pub extern "system" fn Java_dev_slopbot_bloat_1matrix_BloatMatrixPlugin_initTls<'caller>(
    mut unowned_env: EnvUnowned<'caller>,
    _class: JClass<'caller>,
    context: JObject<'caller>,
) {
    unowned_env
        .with_env(|env| rustls_platform_verifier::android::init_with_env(env, context))
        .resolve::<ThrowRuntimeExAndDefault>();
}
