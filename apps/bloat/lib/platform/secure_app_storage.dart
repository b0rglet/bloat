import 'package:desktop_services/desktop_services.dart' as os;
import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// OS-protected records only; callers own record formats and account policy.
class SecureAppStorage {
  const SecureAppStorage();

  // Private macOS builds use the login keychain without a provisioning profile.
  static const _storage = FlutterSecureStorage(
    mOptions: MacOsOptions(usesDataProtectionKeychain: false),
  );
  static const _desktop = os.DesktopServices();
  bool get _windows =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.windows;

  Future<String?> read(String key) =>
      _windows ? _desktop.storage.read(key) : _storage.read(key: key);
  Future<void> write(String key, String value) => _windows
      ? _desktop.storage.write(key, value)
      : _storage.write(key: key, value: value);
  Future<void> delete(String key) =>
      _windows ? _desktop.storage.delete(key) : _storage.delete(key: key);
}
