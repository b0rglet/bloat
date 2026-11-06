// Disposable real operations through the public manual ABI; credentials use stdin.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:bloat_matrix/bloat_matrix.dart';

Future<void> _abandonedSearch((SendPort, Map<String, dynamic>) input) async {
  final config = input.$2;
  final session = await ChatSession.login(
    homeserver: config['server'] as String,
    username: 'alice',
    password: config['password'] as String,
    dataPath: '${config['path']}-isolate',
    storeSecret: config['secret'] as String,
  );
  late StreamSubscription<CachedSearchBatch> search;
  search = session.searchCachedMessages('cachedapricot').listen((_) {
    search.pause();
    input.$1.send(true);
  });
}

Future<void> main() async {
  ChatSession? session;
  StreamSubscription<RoomUpdate>? rooms;
  StreamSubscription<TimelineUpdate>? timeline;
  final searches = <StreamSubscription<CachedSearchBatch>>[];
  Object? error;
  bool passed = false;
  Future<void> until(bool Function() predicate) async {
    final deadline = DateTime.now().add(const Duration(seconds: 90));
    while (!predicate()) {
      if (error != null || DateTime.now().isAfter(deadline)) {
        throw StateError('Maintenance fixture state was not reached.');
      }
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }
  }

  void marker(String stage) =>
      stdout.writeln(jsonEncode({'bloat_maintenance': true, 'stage': stage}));
  try {
    final input = await stdin
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .first;
    final config = jsonDecode(input) as Map<String, dynamic>;
    final uri = Uri.parse(config['server'] as String);
    if (uri.scheme != 'http' ||
        uri.host != '127.0.0.1' ||
        await Directory(config['path'] as String).exists()) {
      throw StateError('A disposable loopback fixture is required.');
    }
    session = await ChatSession.login(
      homeserver: uri.toString(),
      username: 'alice',
      password: config['password'] as String,
      dataPath: config['path'] as String,
      storeSecret: config['secret'] as String,
    );
    marker('session_open');
    bool joined = false;
    rooms = session.watchRooms().listen(
      (u) => joined = u.rooms.any((r) => r.id == config['room']),
      onError: (Object e) => error = e,
    );
    await until(() => joined);
    marker('joined');

    final directory = await session.roomDirectory(
      config['room'] as String,
      query: 'bob',
    );
    if (directory.members.every((m) => m.id != '@bob:bloat.local') ||
        directory.matched != 1) {
      throw StateError('Room directory query did not return the peer.');
    }
    final created = await session.createPrivateRoom(
      'ABI encrypted group',
      'ABI initial topic',
    );
    final createdId = created.room!.id;
    RoomDirectory? group;
    for (var attempt = 0; attempt < 100; attempt++) {
      try {
        group = await session.roomDirectory(createdId);
        break;
      } on CoreError catch (e) {
        if (!e.retryable) rethrow;
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
    }
    if (group == null ||
        !group.encrypted ||
        !group.canInvite ||
        !group.canSetName ||
        !group.canSetTopic) {
      throw StateError('New encrypted room or owner permissions missing.');
    }
    await session.setRoomName(createdId, 'ABI renamed group');
    await session.setRoomTopic(createdId, 'ABI updated topic');
    await session.inviteRoomMember(createdId, '@bob:bloat.local');
    bool groupUpdated = false;
    for (var attempt = 0; attempt < 100; attempt++) {
      final value = await session.roomDirectory(createdId, query: 'bob');
      if (value.name == 'ABI renamed group' &&
          value.topic == 'ABI updated topic' &&
          value.members.any(
            (m) => m.id == '@bob:bloat.local' && m.membership == 'invite',
          )) {
        groupUpdated = true;
        break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    if (!groupUpdated) {
      throw StateError('Room settings/invitation did not sync.');
    }
    marker('directory_management_passed');
    TimelineMessage? target;
    timeline = session
        .watchTimeline(roomId: config['room'] as String, subscriptionId: 1)
        .listen((u) {
          for (final message in u.messages) {
            if (message.eventId == config['event']) target = message;
          }
        }, onError: (Object e) => error = e);
    await until(() => target != null);
    marker('timeline_ready');
    var firstDone = false;
    CachedSearchBatch? apricot, pear;
    searches.add(
      session
          .searchCachedMessages(
            'cachedapricot',
            roomId: config['room'] as String,
          )
          .listen((value) {
            apricot = value;
            firstDone = true;
          }, onError: (Object e) => error = e),
    );
    await until(() => firstDone);
    marker('initial_search');
    if (target!.kind == MessageKind.missingKeys &&
        apricot!.results.isNotEmpty) {
      throw StateError('Undecryptable text was indexed.');
    }
    await session.recoverKeys(recoveryKey: config['recovery'] as String);
    marker('keys_restored');
    await until(
      () => apricot?.results.any((r) => r.eventId == config['event']) == true,
    );
    searches.add(
      session
          .searchCachedMessages('cachedpear', roomId: config['room'] as String)
          .listen((value) => pear = value, onError: (Object e) => error = e),
    );
    marker('watching');
    await until(
      () =>
          apricot?.results.isEmpty == true &&
          pear?.results.any((r) => r.eventId == config['event']) == true,
    );
    marker('edited');
    await until(() => pear?.results.isEmpty == true);
    final devices = await session.accountDevices();
    final current = devices.singleWhere((d) => d.current);
    var blocked = false;
    try {
      final attempt = await session.beginDeviceRemoval(current.id);
      attempt?.dispose();
    } on CoreError catch (e) {
      blocked = e.kind == CoreErrorKind.invalidInput;
    }
    if (!blocked) throw StateError('Current device removal was not blocked.');
    if (!(await session.mediaStorageUsage()).known) {
      throw StateError('Media usage was not reported.');
    }
    await session.clearDownloadedMedia();
    var invalidRejected = false;
    try {
      await session.searchCachedMessages('x').first;
    } on CoreError catch (e) {
      invalidRejected = e.kind == CoreErrorKind.invalidInput;
    }
    if (!invalidRejected) throw StateError('Short search was accepted.');
    for (final (roomId, kind) in [
      ('not-a-room-id', CoreErrorKind.invalidInput),
      ('!unknown-search-room:bloat.local', CoreErrorKind.roomUnavailable),
    ]) {
      marker('search_scope_${kind.name}');
      CoreError? rejection;
      try {
        await session
            .searchCachedMessages('cachedpear', roomId: roomId)
            .first
            .timeout(const Duration(seconds: 10));
      } on CoreError catch (error) {
        rejection = error;
      }
      if (rejection?.kind != kind || rejection!.retryable) {
        throw StateError('Invalid search scope has the wrong error policy.');
      }
    }
    late StreamSubscription<CachedSearchBatch> paused;
    final ready = Completer<void>();
    paused = session.searchCachedMessages('cachedpear').listen((_) {
      paused.pause();
      if (!ready.isCompleted) ready.complete();
    }, onError: ready.completeError);
    await ready.future.timeout(const Duration(seconds: 20));
    await paused.cancel().timeout(const Duration(seconds: 10));
    final abandoned = ReceivePort();
    final isolate = await Isolate.spawn(_abandonedSearch, (
      abandoned.sendPort,
      config,
    ));
    await abandoned.first.timeout(const Duration(seconds: 30));
    isolate.kill(priority: Isolate.immediate);
    abandoned.close();
    await Future<void>.delayed(const Duration(milliseconds: 150));
    await coreVersion();
    passed = true;
    stdout.writeln(
      jsonEncode({
        'bloat_maintenance': true,
        'passed': true,
        'search_edits_redactions': true,
        'search_scope_errors': true,
        'current_device_guard': true,
        'media_controls': true,
        'members_and_room_management': true,
        'paused_cancellation': true,
        'isolate_teardown': true,
      }),
    );
  } catch (e) {
    stdout.writeln(
      jsonEncode({
        'bloat_maintenance': true,
        'passed': false,
        'category': e is CoreError ? e.kind.name : e.runtimeType.toString(),
      }),
    );
    exitCode = 1;
  } finally {
    for (final search in searches) {
      await search.cancel();
    }
    await timeline?.cancel();
    await session?.shutdown();
    session?.dispose();
    await rooms?.cancel();
    if (!passed) exitCode = 1;
  }
}
