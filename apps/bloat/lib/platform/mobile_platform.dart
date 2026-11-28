import 'package:flutter/foundation.dart';

/// iPhone, iPad and Android phones and tablets share the touch shell, mobile
/// presentation, app-lifecycle focus and the absence of desktop notifications.
/// Checks that mean one OS, such as APNs, the iOS Keychain or Duo hardware,
/// still test that OS directly.
bool isMobilePlatform(TargetPlatform platform) =>
    platform == TargetPlatform.iOS || platform == TargetPlatform.android;

/// Whether the running target is a mobile platform; see [isMobilePlatform].
bool get mobilePlatform => !kIsWeb && isMobilePlatform(defaultTargetPlatform);
