import 'package:flutter/foundation.dart';

/// Recovery guidance belongs to Bloat, not the reusable storage transport.
String get secureStorageRecovery {
  if (kIsWeb) return 'Check your system credential storage';
  return switch (defaultTargetPlatform) {
    TargetPlatform.macOS => 'Unlock macOS Keychain',
    TargetPlatform.windows => 'Check your Windows sign-in and disk access',
    TargetPlatform.linux => 'Unlock your desktop credential store',
    _ => 'Check your system credential storage',
  };
}
