import 'dart:async';

import 'package:bloat/platform/secure_app_storage.dart';

/// Logical record boundary for account/preferences recovery tests. Aggregate
/// Keychain encoding and native provider behavior have separate coverage.
class CallbackSecureAppStorage extends SecureAppStorage {
  const CallbackSecureAppStorage(this.handle, {this.keyNames});

  final Iterable<String> Function()? keyNames;

  @override
  Future<List<String>> iosCredentialNames() async =>
      keyNames?.call().toList() ?? [];

  final FutureOr<String?> Function(String method, String key, String? value)
  handle;

  @override
  Future<String?> read(String key) async => handle('read', key, null);

  @override
  Future<void> write(String key, String value) async {
    await handle('write', key, value);
  }

  @override
  Future<void> delete(String key) async {
    await handle('delete', key, null);
  }
}
