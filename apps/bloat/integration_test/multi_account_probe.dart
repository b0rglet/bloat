// Real production backends and encrypted stores, with explicitly injected RAM
// credential storage. No OS vault, visible window or desktop notification calls.
import 'dart:async';
import 'dart:io';

import 'package:bloat/core/models.dart';
import 'package:bloat/core/native_backend.dart';
import 'package:bloat/core/workspace.dart';
import 'package:bloat/platform/account_registry.dart';
import 'package:bloat/platform/secure_app_storage.dart';
import 'package:bloat/platform/session_vault.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

const _relay = MethodChannel('dev.slopbot.bloat/quit_probe');
const _registrationFailure = ChatFailure(
  'Synthetic account registration failure.',
  kind: ChatFailureKind.storage,
  retryable: true,
);

class _MemoryStorage extends SecureAppStorage {
  final records = <String, String>{};
  String? failNextReadKey, failAfterNextWriteKey;
  @override
  Future<String?> read(String key) async {
    if (key == failNextReadKey) {
      failNextReadKey = null;
      throw _registrationFailure;
    }
    return records[key];
  }

  @override
  Future<void> write(String key, String value) async {
    records[key] = value;
    if (key == failAfterNextWriteKey) {
      failAfterNextWriteKey = null;
      throw _registrationFailure;
    }
  }

  @override
  Future<void> delete(String key) async => records.remove(key);
}

void _check(bool value) {
  if (!value) throw StateError('Multi-account fixture check failed');
}

Future<void> _expectRegistrationFailure(
  Future<NativeBackend> Function() signIn,
) async {
  NativeBackend? unexpected;
  Object? failure;
  try {
    unexpected = await signIn();
  } catch (error) {
    failure = error;
  } finally {
    await unexpected?.shutdown();
  }
  _check(identical(failure, _registrationFailure));
}

class _ObservedAccount {
  _ObservedAccount(this.backend, this.roomId) {
    _rooms = backend.watchRooms().listen(
      (value) => rooms = value,
      onError: _failed,
    );
  }
  final NativeBackend backend;
  final String roomId;
  late final StreamSubscription<RoomListUpdate> _rooms;
  StreamSubscription<TimelineBatch>? _timeline;
  RoomListUpdate? rooms;
  List<ChatMessage> messages = [];
  Object? error;
  bool closed = false;
  void _failed(Object value) => error = value;
  bool get online =>
      rooms?.status == ConnectionStatus.online &&
      rooms!.rooms.any((room) => room.id == roomId && room.encrypted);
  void open() {
    _timeline = backend
        .watchTimeline(roomId, 1)
        .listen((value) => messages = value.messages, onError: _failed);
  }

  ChatMessage? message(String body) => messages
      .where(
        (m) =>
            m.body == body && m.eventId != null && m.status == SendStatus.sent,
      )
      .firstOrNull;
  Future<void> close() async {
    if (closed) return;
    await _timeline?.cancel();
    await _rooms.cancel();
    await backend.shutdown();
    closed = true;
  }
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final live = <_ObservedAccount>[];
  var stage = 'configuration';
  Map<String, Object>? result;
  Future<void> accountStage(String phase, int index) async {
    stage = 'multi-account-$phase-${index + 1}';
    await _relay.invokeMethod<void>('stage', stage);
  }

  Future<void> until(bool Function() condition) async {
    final clock = Stopwatch()..start();
    while (!condition()) {
      if (live.any((account) => account.error != null) ||
          clock.elapsed > const Duration(seconds: 45)) {
        throw StateError('Multi-account fixture did not become ready');
      }
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  try {
    final config = Map<String, dynamic>.from(
      (await _relay.invokeMethod<Map>('config'))!,
    );
    final server = config['server'] as String, path = config['path'] as String;
    final room = config['room'] as String, count = config['count'] as int;
    final uri = Uri.parse(server);
    _check(
      uri.scheme == 'http' &&
          uri.host == '127.0.0.1' &&
          [1, 2, 3, 4].contains(count),
    );
    _check(!await Directory(path).exists());
    final storage = _MemoryStorage();
    final registry = AccountRegistry(
      namespace: 'multi-account-fixture',
      storage: storage,
    );
    final users = ['alice', 'bob', 'charlie', 'dana'].take(count).toList();
    final startup = Stopwatch()..start();
    stage = 'login';
    await _relay.invokeMethod<void>('stage', 'login');
    for (final user in users) {
      final index = users.indexOf(user);
      await accountStage('login', index);
      Future<NativeBackend> signIn() => NativeBackend.login(
        homeserver: server,
        username: user,
        password: config['password'] as String,
        storageRoot: path,
        registry: registry,
      );
      final NativeBackend backend;
      if (index == 0) {
        // An acknowledged journal write can still report failure. Acquisition
        // must retain that device and encrypted store for journal recovery.
        final journal = '${registry.namespace}.accounts.pending.v1';
        storage.failAfterNextWriteKey = journal;
        await _expectRegistrationFailure(signIn);
        // Failure cleanup may already have finished the committed journal
        // while checkpointing the final SDK credentials before releasing it.
        final entry = (await registry.list()).single;
        final vault = registry.vaultForAccount(entry.storeId);
        final saved = (await vault.read())!;
        _check(await Directory('$path/accounts/${saved.storeId}').exists());
        backend = (await NativeBackend.restore(
          vault: vault,
          storageRoot: path,
        ))!;
        _check(
          (await backend.accountDevices()).any(
            (device) => device.current && device.id == saved.deviceId,
          ),
        );
      } else {
        backend = await signIn();
      }
      final observed = _ObservedAccount(backend, room);
      live.add(observed);
      await accountStage('rooms', index);
      await until(() => observed.online);
      await accountStage('recovery', index);
      await backend.recoverKeys((config['recovery'] as Map)[user] as String);
      await accountStage('timeline', index);
      observed.open();
    }
    await until(() => live.every((account) => account.messages.isNotEmpty));
    final startupMs = startup.elapsedMicroseconds / 1000;
    _check((await registry.list()).length == count);
    _check(
      live
              .map((account) => account.backend.notificationAccountId)
              .toSet()
              .length ==
          count,
    );

    stage = 'encrypted-delivery';
    await _relay.invokeMethod<void>('stage', 'timeline');
    final samples = <double>[];
    for (var index = 0; index < 6; index++) {
      final sender = live[index % count];
      final body = 'multi-account-$count-sample-$index';
      final clock = Stopwatch()..start();
      await sender.backend.sendText(room, body);
      await until(() => live.every((account) => account.message(body) != null));
      samples.add(clock.elapsedMicroseconds / 1000);
      for (final account in live) {
        final message = account.message(body)!;
        _check(message.senderId == sender.backend.userId);
        _check(message.isOwn == identical(account, sender));
      }
    }
    var restoreBody = 'multi-account-$count-sample-5';
    var soakMessages = 0;
    var soakElapsedMs = 0;
    if (config['sustained'] == true) {
      // The driver controls traffic and real transport outages. All account
      // owners, observers and this Release process stay alive until finish.
      final finished = Completer<void>();
      final retained = Stopwatch()..start();
      var busy = false;
      Map<String, Object> snapshot() => {
        'accounts': live.length,
        'elapsed_ms': retained.elapsedMilliseconds,
        'rss_bytes': ProcessInfo.currentRss,
        'messages_sent': soakMessages,
        'online': live.map((account) => account.online).toList(),
        'timeline_rows': live
            .map((account) => account.messages.length)
            .toList(),
        'owners': live
            .map((account) => account.backend.notificationAccountId)
            .toList(),
      };
      _relay.setMethodCallHandler((call) async {
        if (call.method != 'control' || busy || finished.isCompleted) {
          throw StateError('Unexpected sustained fixture control');
        }
        busy = true;
        try {
          final command = Map<String, dynamic>.from(call.arguments as Map);
          _check(
            live.every((account) => !account.closed && account.error == null),
          );
          switch (command['operation']) {
            case 'send':
              final sequence = command['sequence'] as int;
              _check(sequence == soakMessages);
              stage = 'sustained-send-$sequence';
              final sender = live[sequence % count];
              final body = 'multi-account-$count-soak-$sequence';
              final clock = Stopwatch()..start();
              await sender.backend.sendText(room, body);
              await until(
                () => live.every((account) => account.message(body) != null),
              );
              final event = live.first.message(body)!.eventId!;
              for (final account in live) {
                final matches = account.messages
                    .where((message) => message.body == body)
                    .toList();
                _check(matches.length == 1);
                final message = matches.single;
                _check(
                  message.eventId == event &&
                      message.senderId == sender.backend.userId &&
                      message.isOwn == identical(account, sender),
                );
              }
              soakMessages++;
              restoreBody = body;
              return {
                ...snapshot(),
                'event': event,
                'body': body,
                'sender_index': sequence % count,
                'delivery_ms': clock.elapsedMicroseconds / 1000,
              };
            case 'offline':
              stage = 'sustained-offline';
              await until(() => live.every((account) => !account.online));
              return snapshot();
            case 'online':
              stage = 'sustained-online';
              await until(() => live.every((account) => account.online));
              return snapshot();
            case 'sample':
              return snapshot();
            case 'finish':
              _check(
                soakMessages > 0 && live.every((account) => account.online),
              );
              soakElapsedMs = retained.elapsedMilliseconds;
              finished.complete();
              return snapshot();
            default:
              throw StateError('Unknown sustained fixture operation');
          }
        } catch (_) {
          if (!finished.isCompleted) {
            finished.completeError(
              StateError('Sustained fixture control failed'),
            );
          }
          return {'failed': true, 'stage': stage};
        } finally {
          busy = false;
        }
      });
      await _relay.invokeMethod<void>('ready', snapshot());
      await finished.future;
      _relay.setMethodCallHandler(null);
    }
    final rss = ProcessInfo.currentRss;
    stage = 'duplicate';
    final original = await registry
        .vaultForAccount(live.first.backend.notificationAccountId)
        .read();
    var duplicateRejected = false;
    NativeBackend? duplicate;
    try {
      duplicate = await NativeBackend.login(
        homeserver: server,
        username: 'alice',
        password: config['password'] as String,
        storageRoot: path,
        registry: registry,
      );
    } on DuplicateAccountFailure {
      duplicateRejected = true;
    } finally {
      await duplicate?.shutdown();
    }
    _check(duplicateRejected && (await registry.list()).length == count);
    _check(
      (await registry.vaultForAccount(original!.storeId).read())?.deviceId ==
          original.deviceId,
    );

    stage = 'registration-failure';
    final devicesBefore = (await live.first.backend.accountDevices())
        .map((device) => device.id)
        .toSet();
    final storesBefore = await Directory('$path/accounts')
        .list()
        .map((entry) => entry.path)
        .toSet();
    final catalogBefore = storage.records['${registry.namespace}.accounts.v1'];
    final savedBefore =
        (await registry.vaultForAccount(original.storeId).read())!.encode();
    // The availability probe succeeds, then the catalog read after native
    // authentication fails before the new account can possibly be persisted.
    storage.failNextReadKey = '${registry.namespace}.accounts.v1';
    await _expectRegistrationFailure(
      () => NativeBackend.login(
        homeserver: server,
        username: 'alice',
        password: config['password'] as String,
        storageRoot: path,
        registry: registry,
      ),
    );
    final devicesAfter = (await live.first.backend.accountDevices())
        .map((device) => device.id)
        .toSet();
    final storesAfter = await Directory('$path/accounts')
        .list()
        .map((entry) => entry.path)
        .toSet();
    _check(
      devicesBefore.length == devicesAfter.length &&
          devicesBefore.containsAll(devicesAfter) &&
          storesBefore.length == storesAfter.length &&
          storesBefore.containsAll(storesAfter),
    );
    _check(
      storage.records['${registry.namespace}.accounts.v1'] == catalogBefore &&
          (await registry.vaultForAccount(original.storeId).read())?.encode() ==
              savedBefore,
    );

    stage = 'workspace';
    for (final account in live) {
      await account.backend.saveWorkspace(
        WorkspaceSnapshot(drafts: {room: 'draft-${account.backend.userId}'}),
      );
    }
    await Future.wait(live.map((account) => account.close()));
    live.clear();
    final saved = <String, StoredAccount>{};
    final entries = await registry.list();
    for (final entry in entries) {
      saved[entry.storeId] = (await registry
          .vaultForAccount(entry.storeId)
          .read())!;
    }
    stage = 'restore';
    await _relay.invokeMethod<void>('stage', 'restore');
    final restoreClock = Stopwatch()..start();
    await Future.wait(
      entries.map((entry) async {
        final backend = (await NativeBackend.restore(
          vault: registry.vaultForAccount(entry.storeId),
          storageRoot: path,
        ))!;
        final observed = _ObservedAccount(backend, room);
        live.add(observed);
        _check(
          backend.initialWorkspace.drafts[room] == 'draft-${backend.userId}',
        );
        // Like the app, open cached history without waiting for the first
        // successful sync; a quiet restored session can long-poll for 25 s.
        observed.open();
        _check(
          (await registry.vaultForAccount(entry.storeId).read())?.deviceId ==
              saved[entry.storeId]!.deviceId,
        );
      }),
    );
    await until(
      () => live.every((account) => account.message(restoreBody) != null),
    );
    final cachedRestoreMs = restoreClock.elapsedMicroseconds / 1000;
    // Preserve restore_ms as all histories available AND every account online.
    // The separate cache observation above does not require sync to finish.
    await until(() => live.every((account) => account.online));
    final restoreMs = restoreClock.elapsedMicroseconds / 1000;

    stage = 'logout-isolation';
    if (count >= 2) {
      final alice = live.firstWhere(
        (a) => a.backend.userId.startsWith('@alice:'),
      );
      final bob = live.firstWhere((a) => a.backend.userId.startsWith('@bob:'));
      await alice.backend.logout();
      await alice.close();
      live.remove(alice);
      final remaining = await registry.list();
      _check(
        remaining.length == count - 1 &&
            remaining.every(
              (entry) => entry.storeId != alice.backend.notificationAccountId,
            ),
      );
      await bob.backend.sendText(room, 'multi-account-$count-survivor');
      await until(
        () => live.every(
          (account) => account.message('multi-account-$count-survivor') != null,
        ),
      );
      _check(
        storage.records.containsKey(
          'multi-account-fixture.archived-store.${alice.backend.notificationAccountId}',
        ),
      );
    }
    samples.sort();
    result = {
      'passed': true,
      'accounts': count,
      'startup_ms': startupMs,
      'cached_restore_ms': cachedRestoreMs,
      'restore_ms': restoreMs,
      'send_p50_ms': samples[samples.length ~/ 2],
      'send_max_ms': samples.last,
      'rss_bytes': rss,
      'duplicate_rejected': true,
      'unpersisted_device_revoked': true,
      'journal_failure_restored': true,
      'same_device_restore': true,
      'logout_isolated': count >= 2,
      if (config['sustained'] == true) ...{
        'sustained_elapsed_ms': soakElapsedMs,
        'sustained_messages': soakMessages,
      },
    };
  } catch (_) {
    result = null;
  } finally {
    for (final account in live) {
      try {
        await account.close().timeout(const Duration(seconds: 15));
      } catch (_) {
        result = null;
      }
    }
  }
  if (result == null) {
    await _relay.invokeMethod<void>('failure', {'stage': stage});
  } else {
    await _relay.invokeMethod<void>('finished', result);
  }
}
