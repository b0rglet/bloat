import 'package:desktop_services/desktop_services.dart' as os;
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// OS-protected records only; callers own record formats and account policy.
/// macOS groups this namespace in one Keychain item, so authorizing Bloat does
/// not require separate approvals for preferences, sessions and account lists.
class SecureAppStorage {
  const SecureAppStorage({this.namespace = 'bloat'});
  final String namespace;

  // Recovery owners use the provider's identity to separate protected stores.
  // Reopening a namespace must retain that identity without caching its data.
  static final _namespaces = <String, SecureAppStorage>{};
  static SecureAppStorage forNamespace(String namespace) => _namespaces
      .putIfAbsent(namespace, () => SecureAppStorage(namespace: namespace));

  // Retained for other platforms; macOS uses the native atomic namespace vault.
  static const _storage = FlutterSecureStorage(
    iOptions: IOSOptions(
      accessibility: KeychainAccessibility.unlocked_this_device,
    ),
    mOptions: MacOsOptions(usesDataProtectionKeychain: false),
  );
  static const _desktop = os.DesktopServices();
  // Windows, Linux and Android keep one unscoped store per application. On
  // Linux, the Secret Service and its unlock prompts run off the GTK main
  // thread. Android encrypts each record under a non-exportable Keystore key.
  bool get _unscoped =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.windows ||
          defaultTargetPlatform == TargetPlatform.linux ||
          defaultTargetPlatform == TargetPlatform.android);
  bool get _macos => !kIsWeb && defaultTargetPlatform == TargetPlatform.macOS;

  /// An uninstall removes the local directory names that older releases used
  /// to discover archived keys. Request item names only from the iOS Keychain.
  Future<List<String>> iosCredentialNames() async =>
      (await const MethodChannel('dev.slopbot.bloat/ios-keychain')
          .invokeListMethod<String>('names', const IOSOptions().accountName)) ??
      [];

  Future<String?> read(String key) => _macos
      ? _desktop.storage.read(key, scope: namespace)
      : _unscoped
      ? _desktop.storage.read(key)
      : _storage.read(key: key);
  Future<void> write(String key, String value) => _macos
      ? _desktop.storage.write(key, value, scope: namespace)
      : _unscoped
      ? _desktop.storage.write(key, value)
      : _storage.write(key: key, value: value);
  Future<void> delete(String key) => _macos
      ? _desktop.storage.delete(key, scope: namespace)
      : _unscoped
      ? _desktop.storage.delete(key)
      : _storage.delete(key: key);
}
