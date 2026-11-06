import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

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

  void _requireValidatedStorage() {
    // The locked Windows dependency can delete an unreadable vault. The private
    // replacement must pass native acceptance and migration tests before use.
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.windows) {
      throw const ChatFailure(
        'Secure sign-in on Windows is not enabled in this development build. '
        'Existing local data has been preserved.',
        kind: ChatFailureKind.storage,
      );
    }
  }

  Future<StoredAccount?> read() async {
    _requireValidatedStorage();
    try {
      final value = await _storage.read(key: _accountKey);
      return value == null ? null : StoredAccount.decode(value);
    } on ChatFailure {
      rethrow;
    } catch (_) {
      throw const ChatFailure(
        'Could not unlock your saved account. Unlock your system keychain and retry.',
      );
    }
  }

  Future<void> checkAvailable() async {
    _requireValidatedStorage();
    try {
      final probe = secureRandomHex(16);
      await _storage.write(key: _probeKey, value: probe);
      if (await _storage.read(key: _probeKey) != probe) {
        throw const ChatFailure(
          'Secure storage did not retain the account key.',
        );
      }
      await _storage.delete(key: _probeKey);
    } catch (_) {
      throw const ChatFailure(
        'Secure credential storage is unavailable. Unlock your system keychain before signing in.',
      );
    }
  }

  Future<void> write(StoredAccount account) async {
    _requireValidatedStorage();
    try {
      await _storage.write(key: _accountKey, value: account.encode());
    } catch (_) {
      throw const ChatFailure(
        'Could not save the session securely. Check your system keychain and try again.',
      );
    }
  }

  Future<void> delete() async {
    _requireValidatedStorage();
    // Darwin also probes synchronizable items during delete. In an unsigned
    // sandboxed build that probe can fail when the login-keychain item is absent.
    try {
      if (await _storage.read(key: _accountKey) != null) {
        await _storage.delete(key: _accountKey);
      }
    } catch (_) {
      throw const ChatFailure(
        'Could not remove the saved sign-in from secure storage. Check your system keychain and try again.',
        kind: ChatFailureKind.storage,
        retryable: true,
      );
    }
  }

  Future<void> preserveStoreKey(StoredAccount account) async {
    _requireValidatedStorage();
    // Retain access to the local crypto store without retaining a login token.
    try {
      await _storage.write(
        key: '$namespace.archived-store.${account.storeId}',
        value: jsonEncode({
          'storeId': account.storeId,
          'storeSecret': account.storeSecret,
          'userId': account.userId,
          'deviceId': account.deviceId,
        }),
      );
    } catch (_) {
      throw const ChatFailure(
        'Could not preserve the local encryption key. Check your system keychain before signing out.',
        kind: ChatFailureKind.storage,
        retryable: true,
      );
    }
  }

  Future<void> deleteArchivedStoreKey(String storeId) async {
    _requireValidatedStorage();
    if (!RegExp(r'^[a-f0-9]{32}$').hasMatch(storeId)) {
      throw const FormatException('Invalid store ID');
    }
    final key = '$namespace.archived-store.$storeId';
    try {
      if (await _storage.read(key: key) != null) {
        await _storage.delete(key: key);
      }
    } catch (_) {
      throw const ChatFailure(
        'Could not remove the saved local encryption key. Check your system keychain and try again.',
        kind: ChatFailureKind.storage,
        retryable: true,
      );
    }
  }
}
