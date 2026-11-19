import 'dart:convert';
import 'dart:math';

import '../core/models.dart';
import 'account_registry.dart';
import 'secure_app_storage.dart';
import 'secure_storage_help.dart';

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
  const SessionVault({this.namespace = 'bloat', SecureAppStorage? storage})
    : _providedStorage = storage;
  factory SessionVault.forAccount(
    String storeId, {
    String namespace = 'bloat',
  }) {
    if (!RegExp(r'^[a-f0-9]{32}$').hasMatch(storeId)) {
      throw const FormatException('Invalid account ID');
    }
    return AccountRegistry(namespace: namespace).vaultForAccount(storeId);
  }
  final String namespace;

  // Bloat does not share credentials with another app. The macOS login
  // keychain avoids requiring a provisioning profile for private local builds.
  final SecureAppStorage? _providedStorage;
  SecureAppStorage get storage =>
      _providedStorage ?? SecureAppStorage.forNamespace(namespace);
  String get _accountKey => '$namespace.account.v1';
  Future<String?> _read(String key) => storage.read(key);
  Future<void> _write(String key, String value) => storage.write(key, value);
  Future<void> _delete(String key) => storage.delete(key);

  Future<StoredAccount?> read() async {
    try {
      final value = await _read(_accountKey);
      return value == null ? null : StoredAccount.decode(value);
    } on ChatFailure {
      rethrow;
    } catch (_) {
      throw ChatFailure(
        'Could not read your saved account. Existing data was preserved. $secureStorageRecovery and retry.',
        kind: ChatFailureKind.storage,
        retryable: true,
      );
    }
  }

  Future<void> checkAvailable() async {
    try {
      final probe = secureRandomHex(16);
      final probeKey = '$namespace.storage-check.$probe';
      await _write(probeKey, probe);
      var verified = false;
      try {
        if (await _read(probeKey) != probe) {
          throw const ChatFailure(
            'Secure storage did not retain the account key.',
          );
        }
        verified = true;
      } finally {
        try {
          await _delete(probeKey);
        } catch (_) {
          // Preserve a verification failure if cleanup also fails. A failed
          // deletion after a successful check is itself a storage failure.
          if (verified) rethrow;
        }
      }
    } catch (_) {
      throw ChatFailure(
        'Secure credential storage is unavailable. $secureStorageRecovery before signing in.',
        kind: ChatFailureKind.storage,
        retryable: true,
      );
    }
  }

  Future<void> write(StoredAccount account) async {
    try {
      await _write(_accountKey, account.encode());
    } catch (_) {
      throw ChatFailure(
        'Could not save the session securely. $secureStorageRecovery and retry.',
        kind: ChatFailureKind.storage,
        retryable: true,
      );
    }
  }

  Future<void> delete() async {
    // Skip absent records so removal remains idempotent across storage providers.
    try {
      if (await _read(_accountKey) != null) {
        await _delete(_accountKey);
      }
    } catch (_) {
      throw ChatFailure(
        'Could not remove the saved sign-in from secure storage. $secureStorageRecovery and retry.',
        kind: ChatFailureKind.storage,
        retryable: true,
      );
    }
  }

  Future<({ArchivedAccountInfo info, String secret})?> readArchivedKey(
    String id,
  ) async {
    if (!RegExp(r'^[a-f0-9]{32}$').hasMatch(id)) {
      throw const FormatException('Invalid store ID');
    }
    final encoded = await _read('$namespace.archived-store.$id');
    if (encoded == null) return null;
    if (jsonDecode(encoded)
        case {
          'storeId': final String storeId,
          'userId': final String userId,
          'deviceId': final String deviceId,
          'storeSecret': final String secret,
        }
        when storeId == id &&
            userId.isNotEmpty &&
            deviceId.isNotEmpty &&
            secret.isNotEmpty) {
      return (
        info: (storeId: id, userId: userId, deviceId: deviceId),
        secret: secret,
      );
    }
    throw const FormatException('Invalid archive key record');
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
      await AccountRegistry(
        namespace: namespace,
        storage: storage,
      ).rememberArchive((
        storeId: account.storeId,
        userId: account.userId,
        deviceId: account.deviceId,
      ));
    } catch (_) {
      throw ChatFailure(
        'Could not preserve the local encryption key. $secureStorageRecovery before signing out.',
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
      await AccountRegistry(
        namespace: namespace,
        storage: storage,
      ).forgetArchive(storeId);
    } catch (_) {
      throw ChatFailure(
        'Could not remove the saved local encryption key. $secureStorageRecovery and retry.',
        kind: ChatFailureKind.storage,
        retryable: true,
      );
    }
  }
}
