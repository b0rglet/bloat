import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:desktop_services/desktop_services.dart' as os;

import '../core/models.dart';

class StoredAccount {
  const StoredAccount({
    required this.storeId,
    required this.storeSecret,
    required this.homeserver,
    required this.userId,
    required this.deviceId,
    required this.sessionJson,
  });

  final String storeId;
  final String storeSecret;
  final String homeserver;
  final String userId;
  final String deviceId;
  final String sessionJson;

  String encode() => jsonEncode({
    'version': 1,
    'storeId': storeId,
    'storeSecret': storeSecret,
    'homeserver': homeserver,
    'userId': userId,
    'deviceId': deviceId,
    'sessionJson': sessionJson,
  });

  static StoredAccount decode(String value) {
    try {
      final json = jsonDecode(value) as Map<String, dynamic>;
      final id = json['storeId'] as String;
      if (json['version'] != 1 || !RegExp(r'^[a-f0-9]{32}$').hasMatch(id)) {
        throw const FormatException();
      }
      return StoredAccount(
        storeId: id,
        storeSecret: json['storeSecret'] as String,
        homeserver: json['homeserver'] as String,
        userId: json['userId'] as String,
        deviceId: json['deviceId'] as String,
        sessionJson: json['sessionJson'] as String,
      );
    } catch (_) {
      throw const ChatFailure(
        'The saved account could not be read. Your local data has been preserved.',
      );
    }
  }
}

String secureRandomHex(int bytes) {
  final random = Random.secure();
  return List.generate(
    bytes,
    (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();
}

class SessionVault {
  const SessionVault({this.namespace = 'bloat'});
  final String namespace;

  // Bloat does not share credentials with another app. The macOS login
  // keychain avoids requiring a provisioning profile for private local builds.
  static const _storage = FlutterSecureStorage(
    mOptions: MacOsOptions(usesDataProtectionKeychain: false),
  );
  String get _accountKey => '$namespace.account.v1';
  String get _probeKey => '$namespace.storage-check.v1';

  static const _desktop = os.DesktopServices();
  bool get _windows =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.windows;
  Future<String?> _read(String key) =>
      _windows ? _desktop.storage.read(key) : _storage.read(key: key);
  Future<void> _write(String key, String value) => _windows
      ? _desktop.storage.write(key, value)
      : _storage.write(key: key, value: value);
  Future<void> _delete(String key) =>
      _windows ? _desktop.storage.delete(key) : _storage.delete(key: key);
  String _storageMessage(String macMessage, String windowsMessage) =>
      _windows ? windowsMessage : macMessage;

  Future<StoredAccount?> read() async {
    try {
      final value = await _read(_accountKey);
      return value == null ? null : StoredAccount.decode(value);
    } on ChatFailure {
      rethrow;
    } catch (_) {
      throw ChatFailure(
        _storageMessage(
          'Could not unlock your saved account. Unlock your system keychain and retry.',
          'Could not read your saved account from Windows secure storage. Existing data was preserved; retry after checking your Windows sign-in and disk access.',
        ),
      );
    }
  }

  Future<void> checkAvailable() async {
    try {
      final probe = secureRandomHex(16);
      await _write(_probeKey, probe);
      if (await _read(_probeKey) != probe) {
        throw const ChatFailure(
          'Secure storage did not retain the account key.',
        );
      }
      await _delete(_probeKey);
    } catch (_) {
      throw ChatFailure(
        _storageMessage(
          'Secure credential storage is unavailable. Unlock your system keychain before signing in.',
          'Windows secure storage is unavailable. Check your Windows sign-in and disk access before signing in.',
        ),
      );
    }
  }

  Future<void> write(StoredAccount account) async {
    try {
      await _write(_accountKey, account.encode());
    } catch (_) {
      throw ChatFailure(
        _storageMessage(
          'Could not save the session securely. Check your system keychain and try again.',
          'Could not save the session securely. Check your Windows sign-in, disk space and file access, then retry.',
        ),
      );
    }
  }

  Future<void> delete() async {
    // Darwin also probes synchronizable items during delete. In an unsigned
    // sandboxed build that probe can fail when the login-keychain item is absent.
    try {
      if (await _read(_accountKey) != null) {
        await _delete(_accountKey);
      }
    } catch (_) {
      throw ChatFailure(
        _storageMessage(
          'Could not remove the saved sign-in from secure storage. Check your system keychain and try again.',
          'Could not remove the saved sign-in from Windows secure storage. Check disk access and retry.',
        ),
        kind: ChatFailureKind.storage,
        retryable: true,
      );
    }
  }

  Future<void> preserveStoreKey(StoredAccount account) async {
    // Retain access to the local crypto store without retaining a login token.
    try {
      await _write(
        '$namespace.archived-store.${account.storeId}',
        jsonEncode({
          'storeId': account.storeId,
          'storeSecret': account.storeSecret,
          'userId': account.userId,
          'deviceId': account.deviceId,
        }),
      );
    } catch (_) {
      throw ChatFailure(
        _storageMessage(
          'Could not preserve the local encryption key. Check your system keychain before signing out.',
          'Could not preserve the local encryption key. Check Windows secure storage before signing out.',
        ),
        kind: ChatFailureKind.storage,
        retryable: true,
      );
    }
  }

  Future<void> deleteArchivedStoreKey(String storeId) async {
    if (!RegExp(r'^[a-f0-9]{32}$').hasMatch(storeId)) {
      throw const FormatException('Invalid store ID');
    }
    final key = '$namespace.archived-store.$storeId';
    try {
      if (await _read(key) != null) {
        await _delete(key);
      }
    } catch (_) {
      throw ChatFailure(
        _storageMessage(
          'Could not remove the saved local encryption key. Check your system keychain and try again.',
          'Could not remove the saved local encryption key from Windows secure storage. Check disk access and retry.',
        ),
        kind: ChatFailureKind.storage,
        retryable: true,
      );
    }
  }
}
