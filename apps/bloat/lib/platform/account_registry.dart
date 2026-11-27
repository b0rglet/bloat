import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

import '../core/models.dart';
import 'desktop_services.dart';
import 'secure_app_storage.dart';
import 'session_vault.dart';

void _validateStoreId(String value) {
  if (!RegExp(r'^[a-f0-9]{32}$').hasMatch(value)) {
    throw const FormatException('Invalid account ID');
  }
}

class StoredAccountInfo {
  const StoredAccountInfo({
    required this.storeId,
    required this.userId,
    required this.homeserver,
  });
  final String storeId, userId, homeserver;

  factory StoredAccountInfo._fromAccount(StoredAccount value) =>
      StoredAccountInfo(
        storeId: value.storeId,
        userId: value.userId,
        homeserver: value.homeserver,
      );

  Map<String, String> _toJson() => {
    'storeId': storeId,
    'userId': userId,
    'homeserver': homeserver,
  };
}

typedef _RetiredPusher = ({
  String userId,
  String server,
  String appId,
  String key,
});

typedef ArchivedAccountInfo = ({
  String storeId,
  String userId,
  String deviceId,
});

typedef ArchiveCatalog<T> = ({
  List<T> entries,
  int unreadable,
  Set<String> damaged,
});

class DamagedAccountRecord extends ChatFailure {
  const DamagedAccountRecord()
    : super(
        'The saved account record is missing or unreadable. Local history has been preserved.',
      );
}

class DuplicateAccountFailure extends ChatFailure {
  const DuplicateAccountFailure()
    : super(
        'This Matrix account is already signed in. Select its existing account instead.',
        kind: ChatFailureKind.invalidInput,
        retryable: false,
      );
}

/// A recoverable catalog of credential records in OS-protected storage.
/// The journal is also OS-protected: a failed write may have committed, so
/// recover it before publishing the catalog or performing another mutation.
class AccountRegistry {
  const AccountRegistry({
    this.namespace = 'bloat',
    SecureAppStorage? storage,
    this._iosInstallation,
  }) : _providedStorage = storage;
  final Directory? _iosInstallation;
  final String namespace;
  final SecureAppStorage? _providedStorage;
  SecureAppStorage get storage =>
      _providedStorage ?? SecureAppStorage.forNamespace(namespace);
  SecureAppStorage get _storage => storage;
  static final _transactions = <String, Future<void>>{};
  String get _catalogKey => '$namespace.accounts.v1';
  String get _journalKey => '$namespace.accounts.pending.v1';
  String get _legacyKey => '$namespace.account.v1';
  String _accountKey(String id) => '$namespace.account.$id.v1';
  String _preferencesKey(String id) => '$namespace.notifications.$id.v1';

  SessionVault vaultForAccount(String storeId) {
    _validateStoreId(storeId);
    return AccountSessionVault(this, storeId);
  }

  Future<void> checkAvailable() => _transaction(() async {
    await _prepareInstallation();
    final probe = secureRandomHex(16),
        key = '$namespace.storage-check.${secureRandomHex(16)}';
    await _storage.write(key, probe);
    var verified = false;
    try {
      if (await _storage.read(key) != probe) throw const FormatException();
      verified = true;
    } finally {
      try {
        await _storage.delete(key);
      } catch (_) {
        // Preserve a failed verification if cleanup also fails. A failed
        // deletion after successful verification is itself a storage failure.
        if (verified) rethrow;
      }
    }
  });

  Future<T> _transaction<T>(Future<T> Function() action) async {
    final previous = _transactions[namespace] ?? Future<void>.value();
    final completion = Completer<void>();
    _transactions[namespace] = completion.future;
    await previous;
    try {
      await _recover();
      return await action();
    } on ChatFailure {
      rethrow;
    } catch (_) {
      throw const ChatFailure(
        'Could not update saved accounts in secure storage. Existing account data has been preserved; retry when secure storage is available.',
        kind: ChatFailureKind.storage,
        retryable: true,
      );
    } finally {
      completion.complete();
      if (identical(_transactions[namespace], completion.future)) {
        _transactions.remove(namespace);
      }
    }
  }

  Future<List<StoredAccountInfo>> _catalog() async {
    final encoded = await _storage.read(_catalogKey);
    if (encoded == null) return [];
    final value = jsonDecode(encoded) as Map<String, dynamic>;
    if (value['version'] != 1) throw const FormatException();
    final entries = <StoredAccountInfo>[];
    final ids = <String>{}, users = <String>{};
    for (final raw in value['accounts'] as List) {
      final item = raw as Map<String, dynamic>;
      final id = item['storeId'] as String;
      final user = item['userId'] as String;
      final server = item['homeserver'] as String;
      _validateStoreId(id);
      if (!ids.add(id) || !users.add(user) || user.isEmpty || server.isEmpty) {
        throw const FormatException();
      }
      entries.add(
        StoredAccountInfo(storeId: id, userId: user, homeserver: server),
      );
    }
    return entries;
  }

  String get _archiveKey => '$namespace.archives.v1';

  Future<Map<String, ArchivedAccountInfo>> _archiveCatalog() async {
    final record = await _storage.read(_archiveKey);
    final result = <String, ArchivedAccountInfo>{};
    if (record != null) {
      for (final entry in jsonDecode(record) as List) {
        final id = entry['storeId'] as String;
        _validateStoreId(id);
        result[id] = (
          storeId: id,
          userId: entry['userId'] as String,
          deviceId: entry['deviceId'] as String,
        );
      }
    }
    return result;
  }

  Future<void> _writeArchives(Map<String, ArchivedAccountInfo> entries) =>
      entries.isEmpty
      ? _storage.delete(_archiveKey)
      : _storage.write(
          _archiveKey,
          jsonEncode([
            for (final a in entries.values)
              {
                'storeId': a.storeId,
                'userId': a.userId,
                'deviceId': a.deviceId,
              },
          ]),
        );

  Future<void> rememberArchive(ArchivedAccountInfo info) =>
      _transaction(() async {
        _validateStoreId(info.storeId);
        final archives = await _archiveCatalog();
        if (archives[info.storeId] == info) return;
        archives[info.storeId] = info;
        await _writeArchives(archives);
      });

  Future<void> forgetArchive(String id) => _transaction(() async {
    final archives = await _archiveCatalog();
    if (archives.remove(id) != null) await _writeArchives(archives);
  });

  String _damagedRecord(String id) => '$namespace.damaged-account.$id.v1';
  String get _damagedIndex => '$namespace.damaged-accounts.v1';

  Future<Map<String, String?>> _damagedOwners() async {
    final encoded = await _storage.read(_damagedIndex);
    if (encoded == null) return {};
    final owners = Map<String, String?>.from(jsonDecode(encoded) as Map);
    owners.keys.forEach(_validateStoreId);
    return owners;
  }

  Future<void> _markDamaged(
    String id,
    bool present, {
    String? expectedUser,
  }) async {
    final owners = await _damagedOwners();
    if (present) {
      if (owners.containsKey(id) &&
          (expectedUser == null || owners[id] == expectedUser)) {
        return;
      }
      owners[id] = expectedUser;
    } else {
      if (!owners.containsKey(id)) return;
      owners.remove(id);
    }
    if (owners.isEmpty) {
      await _deletePresent(_damagedIndex);
    } else {
      await _storage.write(_damagedIndex, jsonEncode(owners));
    }
  }

  /// Read the archive fields independently of the sign-in envelope version and token.
  /// Reject mismatched identities and retain unrecognized records for an explicit decision.
  Future<bool> _recoverDamagedKey(
    String id,
    String raw, {
    String? expectedUser,
  }) async {
    final vault = vaultForAccount(id);
    try {
      final archive = await vault.readArchivedKey(id);
      if (archive != null) {
        return expectedUser == null || archive.info.userId == expectedUser;
      }
    } on FormatException {
      // The damaged account may still contain a valid replacement archive key.
    }
    dynamic value;
    try {
      value = jsonDecode(raw);
    } on FormatException {
      return false;
    }
    if (value
        case {
          'storeId': final String storeId,
          'storeSecret': final String secret,
          'userId': final String user,
          'deviceId': final String device,
        }
        when storeId == id &&
            secret.isNotEmpty &&
            user.startsWith('@') &&
            (expectedUser == null || expectedUser == user) &&
            device.isNotEmpty) {
      await _storage.write(
        '$namespace.archived-store.$id',
        jsonEncode({
          'storeId': id,
          'storeSecret': secret,
          'userId': user,
          'deviceId': device,
        }),
      );
      return true;
    }
    return false;
  }

  Future<void> discardDamagedBackups(Set<String> ids) => _transaction(() async {
    final active = (await _catalog()).map((e) => e.storeId).toSet();
    final owners = await _damagedOwners();
    for (final id in ids.difference(active)) {
      _validateStoreId(id);
      final raw = await _storage.read(_damagedRecord(id));
      if (raw != null) {
        // A repaired record can appear while the confirmation is open.
        await _recoverDamagedKey(id, raw, expectedUser: owners[id]);
        await _storage.delete(_damagedRecord(id));
      }
      await _markDamaged(id, false);
    }
  });

  /// Older sign-outs left a protected record keyed by their local directory ID.
  /// Import descriptors only. The secret is read again on demand by the reader.
  Future<ArchiveCatalog<ArchivedAccountInfo>> listArchives(
    Iterable<String> localStores,
  ) => _transaction(() async {
    await _prepareInstallation();
    final active = (await _catalog()).map((a) => a.storeId).toSet();
    final legacy = await _storage.read(_legacyKey);
    if (legacy != null) active.add(StoredAccount.decode(legacy).storeId);
    final archives = await _archiveCatalog();
    var imported = false, unreadable = 0;
    final damaged = <String>{};
    final owners = await _damagedOwners();
    for (final id in {...localStores, ...owners.keys}.difference(active)) {
      _validateStoreId(id);
      try {
        final backup = await _storage.read(_damagedRecord(id));
        if (backup != null) {
          if (await _recoverDamagedKey(id, backup, expectedUser: owners[id])) {
            await _storage.delete(_damagedRecord(id));
            await _markDamaged(id, false);
          } else {
            damaged.add(id);
            await _markDamaged(id, true);
          }
        }
        if (archives.containsKey(id)) continue;
        final record = await vaultForAccount(id).readArchivedKey(id);
        if (record == null) continue;
        archives[id] = record.info;
        imported = true;
      } catch (_) {
        // A damaged or locked legacy record must not hide other retained stores.
        unreadable++;
      }
    }
    if (imported) await _writeArchives(archives);
    return (
      entries: [
        for (final a in archives.values)
          if (!active.contains(a.storeId)) a,
      ],
      unreadable: unreadable,
      damaged: damaged,
    );
  });

  Future<void> _writeCatalog(List<StoredAccountInfo> entries) => _storage.write(
    _catalogKey,
    jsonEncode({
      'version': 1,
      'accounts': entries.map((e) => e._toJson()).toList(),
    }),
  );

  Future<void> _deletePresent(String key) async {
    if (await _storage.read(key) != null) await _storage.delete(key);
  }

  bool _sameAccount(StoredAccount first, StoredAccount second) =>
      first.storeId == second.storeId &&
      first.storeSecret == second.storeSecret &&
      first.userId == second.userId &&
      first.deviceId == second.deviceId &&
      first.homeserver == second.homeserver;

  Future<void> _finishAdd(StoredAccount account, bool removeLegacy) async {
    final entries = await _catalog();
    final duplicate = entries
        .where((e) => e.userId == account.userId)
        .firstOrNull;
    final existing = entries
        .where((e) => e.storeId == account.storeId)
        .firstOrNull;
    if (duplicate != null && duplicate.storeId != account.storeId ||
        existing != null &&
            (existing.userId != account.userId ||
                existing.homeserver != account.homeserver)) {
      throw const FormatException('Account catalog identity mismatch');
    }
    final saved = await _storage.read(_accountKey(account.storeId));
    if (saved == null) {
      await _storage.write(_accountKey(account.storeId), account.encode());
    } else if (!_sameAccount(StoredAccount.decode(saved), account)) {
      throw const FormatException('Account credential identity mismatch');
    }
    // An existing scoped record can have newer refreshed tokens than the
    // journal or old single-account key. Never overwrite those tokens.
    if (existing == null) {
      await _writeCatalog([
        ...entries,
        StoredAccountInfo._fromAccount(account),
      ]);
    }
    if (removeLegacy) {
      final old = await _storage.read(_legacyKey);
      if (old != null && StoredAccount.decode(old).storeId == account.storeId) {
        await _storage.delete(_legacyKey);
      }
    }
  }

  Future<void> _finishRemove(String id) async {
    _validateStoreId(id);
    final entries = await _catalog();
    final owner = entries.where((entry) => entry.storeId == id).firstOrNull;
    final binding = await _readBinding(id);
    if (binding != null && owner != null) {
      final retired = await _retiredPushers();
      retired.add((
        userId: owner.userId,
        server: owner.homeserver,
        appId: binding.appId,
        key: binding.key,
      ));
      await _writeRetiredPushers(retired);
    }
    await _deletePresent('$namespace.apns.$id.v1');
    await _deletePresent(_accountKey(id));
    await _deletePresent(_preferencesKey(id));
    if (entries.any((e) => e.storeId == id)) {
      await _writeCatalog(entries.where((e) => e.storeId != id).toList());
    }
    final old = await _storage.read(_legacyKey);
    if (old != null && StoredAccount.decode(old).storeId == id) {
      await _storage.delete(_legacyKey);
    }
  }

  Future<void> _recover() async {
    final encoded = await _storage.read(_journalKey);
    if (encoded == null) return;
    final value = jsonDecode(encoded) as Map<String, dynamic>;
    if (value['version'] != 1) throw const FormatException();
    switch (value['operation']) {
      case 'add':
        await _finishAdd(
          StoredAccount.decode(value['account'] as String),
          value['removeLegacy'] == true,
        );
      case 'remove':
        await _finishRemove(value['storeId'] as String);
      default:
        throw const FormatException();
    }
    await _deletePresent(_journalKey);
  }

  Future<void> _migrate() async {
    final encoded = await _storage.read(_legacyKey);
    if (encoded == null) return;
    final account = StoredAccount.decode(encoded);
    await _storage.write(
      _journalKey,
      jsonEncode({
        'version': 1,
        'operation': 'add',
        'account': account.encode(),
        'removeLegacy': true,
      }),
    );
    await _recover();
  }

  Future<void> _prepareInstallation() async {
    var support = _iosInstallation;
    if (support == null) {
      if (!Platform.isIOS || namespace != 'bloat' || _providedStorage != null) {
        return;
      }
      support = await getApplicationSupportDirectory();
    }
    final marker = File('${support.path}/account-install.v1');
    if (await marker.exists()) return;
    // A legacy upgrade or an offloaded app retains its accounts directory.
    // Enumerate the sandbox so a protected-data error cannot masquerade as an uninstall.
    final contents = await support.list(followLinks: false).toList();
    if (!contents.any(
      (entry) =>
          entry.uri.pathSegments.where((s) => s.isNotEmpty).last == 'accounts',
    )) {
      await _migrate();
      for (final account in await _catalog()) {
        await _finishRemove(account.storeId);
      }
      final archives = await _archiveCatalog();
      for (final id in {...archives.keys, ...(await _damagedOwners()).keys}) {
        await _deletePresent('$namespace.archived-store.$id');
        await _deletePresent(_damagedRecord(id));
      }
      await _deletePresent(_damagedIndex);
      if (archives.isNotEmpty) await _writeArchives({});
      final legacy = RegExp(
        '^${RegExp.escape(namespace)}'
        r'\.(archived-store\.[a-f0-9]{32}|'
        r'(account|damaged-account|apns|notifications)\.[a-f0-9]{32}\.v1)$',
      );
      for (final key in await _storage.iosCredentialNames()) {
        if (legacy.hasMatch(key)) await _storage.delete(key);
      }
    }
    await marker.create();
  }

  Future<List<StoredAccountInfo>> list() => _transaction(() async {
    await _prepareInstallation();
    await _migrate();
    return List.unmodifiable(await _catalog());
  });

  Future<SessionVault> register(
    StoredAccount account, {
    void Function()? onPersisting,
  }) => _transaction(() async {
    _validateStoreId(account.storeId);
    await _prepareInstallation();
    await _migrate();
    final entries = await _catalog();
    if (entries.any((e) => e.userId == account.userId)) {
      throw const DuplicateAccountFailure();
    }
    if (entries.any((e) => e.storeId == account.storeId)) {
      throw const FormatException('Account ID already exists');
    }
    onPersisting?.call();
    await _storage.write(
      _journalKey,
      jsonEncode({
        'version': 1,
        'operation': 'add',
        'account': account.encode(),
        'removeLegacy': false,
      }),
    );
    await _recover();
    return vaultForAccount(account.storeId);
  });

  Future<StoredAccount?> _readAccount(String id) => _transaction(() async {
    final info = (await _catalog()).where((e) => e.storeId == id).firstOrNull;
    if (info == null) return null;
    return _decodeAccount(info, await _storage.read(_accountKey(id)));
  });

  StoredAccount _decodeAccount(StoredAccountInfo info, String? value) {
    if (value == null) {
      throw const DamagedAccountRecord();
    }
    final StoredAccount account;
    try {
      account = StoredAccount.decode(value);
    } on ChatFailure {
      throw const DamagedAccountRecord();
    }
    if (account.storeId != info.storeId ||
        account.userId != info.userId ||
        account.homeserver != info.homeserver) {
      throw const DamagedAccountRecord();
    }
    return account;
  }

  Future<void> _writeAccount(
    String id,
    StoredAccount account,
  ) => _transaction(() async {
    final info = (await _catalog()).where((e) => e.storeId == id).firstOrNull;
    final old = await _storage.read(_accountKey(id));
    if (info == null ||
        old == null ||
        account.storeId != id ||
        info.userId != account.userId ||
        info.homeserver != account.homeserver ||
        !_sameAccount(StoredAccount.decode(old), account)) {
      throw const FormatException('Account is absent or its identity changed');
    }
    await _storage.write(_accountKey(id), account.encode());
  });

  Future<void> _remove(
    String id, {
    bool damagedOnly = false,
  }) => _transaction(() async {
    if (damagedOnly) {
      final info = (await _catalog())
          .where((entry) => entry.storeId == id)
          .firstOrNull;
      if (info == null) return;
      final raw = await _storage.read(_accountKey(id));
      try {
        _decodeAccount(info, raw);
        throw const ChatFailure('The saved account changed. Retry opening it.');
      } on DamagedAccountRecord {
        if (raw != null) {
          // A damaged record can still contain the only copy of the store key.
          final backup = _damagedRecord(id);
          final saved = await _storage.read(backup);
          if (saved != null && saved != raw) {
            throw const ChatFailure(
              'A different damaged record is already preserved.',
            );
          }
          if (await _recoverDamagedKey(id, raw, expectedUser: info.userId)) {
            final record = (await vaultForAccount(id).readArchivedKey(id))!;
            final archives = await _archiveCatalog();
            archives[id] = record.info;
            await _writeArchives(archives);
            if (saved != null) await _storage.delete(backup);
            await _markDamaged(id, false);
          } else {
            // Preserve only until the owner can inspect the archive warning or discard it.
            await _markDamaged(id, true, expectedUser: info.userId);
            if (saved == null) await _storage.write(backup, raw);
          }
        }
      }
    }
    await _storage.write(
      _journalKey,
      jsonEncode({'version': 1, 'operation': 'remove', 'storeId': id}),
    );
    await _recover();
  });

  Future<NotificationPreferences> readNotificationPreferences(
    String storeId, {
    NotificationPreferences? legacyPreferences,
  }) => _transaction(() async {
    _validateStoreId(storeId);
    final encoded = await _storage.read(_preferencesKey(storeId));
    if (encoded != null) {
      final value = jsonDecode(encoded) as Map<String, dynamic>;
      if (value['version'] != 1) throw const FormatException();
      return NotificationPreferences.fromMap(value['preferences'] as Map);
    }
    final value = legacyPreferences ?? const NotificationPreferences();
    if (legacyPreferences != null) await _writePreferences(storeId, value);
    return value;
  });

  Future<void> _writePreferences(
    String id,
    NotificationPreferences value,
  ) async {
    if (!(await _catalog()).any((e) => e.storeId == id)) {
      throw const FormatException('Account is no longer registered');
    }
    await _storage.write(
      _preferencesKey(id),
      jsonEncode({'version': 1, 'preferences': value.toMap()}),
    );
  }

  Future<({String appId, String key})?> _readBinding(String id) async {
    final saved = await _storage.read('$namespace.apns.$id.v1');
    if (saved == null) return null;
    final data = jsonDecode(saved) as Map;
    return (appId: data['appId'] as String, key: data['key'] as String);
  }

  Future<({String appId, String key})?> readPushBinding(String id) =>
      _transaction(() {
        _validateStoreId(id);
        return _readBinding(id);
      });

  Future<Set<_RetiredPusher>> _retiredPushers() async {
    final encoded = await _storage.read('$namespace.retired-pushers.v1');
    return {
      if (encoded != null)
        for (final row in jsonDecode(encoded) as List)
          (
            userId: row['userId'] as String,
            server: row['server'] as String,
            appId: row['appId'] as String,
            key: row['key'] as String,
          ),
    };
  }

  Future<void> _writeRetiredPushers(Set<_RetiredPusher> entries) =>
      entries.isEmpty
      ? _deletePresent('$namespace.retired-pushers.v1')
      : _storage.write(
          '$namespace.retired-pushers.v1',
          jsonEncode([
            for (final e in entries)
              {
                'userId': e.userId,
                'server': e.server,
                'appId': e.appId,
                'key': e.key,
              },
          ]),
        );

  /// Removed sign-ins retain only the pusher identity. On reauthentication,
  /// this account can withdraw an offline registration before registering its new token.
  Future<void> retirePushers(
    String id,
    Future<void> Function(String, String) remove,
  ) async {
    final pending = await _transaction(() async {
      final account = (await _catalog())
          .where((entry) => entry.storeId == id)
          .firstOrNull;
      return (await _retiredPushers())
          .where(
            (e) =>
                e.userId == account?.userId && e.server == account?.homeserver,
          )
          .toList();
    });
    for (final entry in pending) {
      await remove(entry.appId, entry.key);
      await _transaction(() async {
        final all = await _retiredPushers();
        if (all.remove(entry)) await _writeRetiredPushers(all);
      });
    }
  }

  Future<void> writePushBinding(
    String id,
    ({String appId, String key})? binding,
  ) => _transaction(() async {
    _validateStoreId(id);
    final key = '$namespace.apns.$id.v1';
    if (binding == null) return _deletePresent(key);
    if (!(await _catalog()).any((account) => account.storeId == id)) {
      throw const FormatException('Account is no longer registered');
    }
    await _storage.write(
      key,
      jsonEncode({'appId': binding.appId, 'key': binding.key}),
    );
  });

  Future<void> writeNotificationPreferences(
    String storeId,
    NotificationPreferences value,
  ) => _transaction(() async {
    _validateStoreId(storeId);
    await _writePreferences(storeId, value);
  });
}

class AccountSessionVault extends SessionVault {
  AccountSessionVault(this._registry, this.storeId)
    : super(namespace: _registry.namespace, storage: _registry.storage);
  final String storeId;
  final AccountRegistry _registry;
  @override
  Future<void> checkAvailable() => _registry.checkAvailable();
  @override
  Future<StoredAccount?> read() => _registry._readAccount(storeId);
  @override
  Future<void> write(StoredAccount account) =>
      _registry._writeAccount(storeId, account);
  @override
  Future<void> delete() => _registry._remove(storeId);
  Future<void> removeDamagedRecord() =>
      _registry._remove(storeId, damagedOnly: true);
}
