import 'package:flutter/foundation.dart';

/// Recovery guidance belongs to Bloat, not the reusable storage transport.
String get secureStorageRecovery {
  if (kIsWeb) return 'Check your system credential storage';
  return switch (defaultTargetPlatform) {
    TargetPlatform.macOS => 'Unlock macOS Keychain',
    TargetPlatform.iOS => 'Unlock your iPhone or iPad and try again',
    TargetPlatform.android => 'Unlock your Android device and try again',
    TargetPlatform.windows => 'Check your Windows sign-in and disk access',
    TargetPlatform.linux => 'Unlock your desktop credential store',
    _ => 'Check your system credential storage',
  };
}
