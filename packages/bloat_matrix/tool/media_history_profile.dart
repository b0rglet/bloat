/// Headless metadata measurements using real encrypted SDK events.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bloat_matrix/bloat_matrix.dart';

// Fixture runtime stays outside the package's production library.
// ignore: avoid_relative_lib_imports
import '../../../tool/lib/javascript_client.dart' show JavaScriptClient;
// ignore: avoid_relative_lib_imports
import '../../../tool/lib/matrix_worker.dart' show eventually;
// ignore: avoid_relative_lib_imports
import '../../../tool/lib/tool_runtime.dart';
import '../../../tool/matrix_fixture.dart';

const _categories = [
  'sync',
  'messages',
  'relations',
  'context',
  'keys',
  'media_download',
  'other',
];

void _check(bool condition, String check) {
  if (!condition) throw ToolFailure('Media history profile: $check.');
}

class _Case {
  _Case(this.name, this.room, this.attachments, {this.from, this.edit});
  final String name, room;
  final Set<String> attachments;
  final String? from, edit;
  Set<String> eventIds = {};
  Map<String, String> revisions = {};
}

Future<void> main(List<String> arguments) => toolMain(() async {
  _check(
    arguments.length == 2 && arguments.first == '--output',
    'expected --output FILE',
  );
  final output = File(arguments[1]);
  _check(output.isAbsolute, 'absolute output required');
  await fixturePrivateDirectory(output.parent);
  final root = await Directory.systemTemp.createTemp('bloat-gallery-profile-');
  await fixturePrivateDirectory(root);
  final results = <Map<String, Object?>>[];
  final controls = <Map<String, Object?>>[];
  final requests = <String, int>{};
  var counting = false, completed = false, cleanupFailed = false;
  String? failureCategory;
  LocalMatrixServer? server;
  FaultProxy? proxy;
  JavaScriptClient? peer;
  ChatSession? session;
  StreamSubscription<RoomUpdate>? rooms;
  StreamSubscription<TimelineUpdate>? timeline;
  Object? streamError;
  final preparation = Stopwatch()..start();
  final bytes = List<int>.generate(4096, (index) => index % 251);
  final nativeLock = jsonDecode(
    await File('${repoRoot.path}/packages/bloat_matrix/dnix.lock')
        .readAsString(),
  );
  final sourceRevision = await capture(['git', 'rev-parse', 'HEAD']);
  try {
    final homeserver = server = await LocalMatrixServer.create(
      Directory('${root.path}/server'),
    );
    await homeserver.start();
    final password = fixtureSecret(24), recovery = fixtureSecret(24);
    await homeserver.register('alice', password);
    final sender = peer = await JavaScriptClient.start();
    await sender.call(
      'login',
      args: {'server': homeserver.url, 'user': 'alice', 'password': password},
    );
    await sender.call(
      'bootstrap',
      args: {'password': password, 'passphrase': recovery},
    );
    final roomIds = <String>[];
    for (final name in [
      'Text-only history',
      'Mixed history',
      'Edited history',
    ]) {
      roomIds.add(
        await sender.call('create_room', args: {'name': name}) as String,
      );
    }
    Future<void> seed(String room, int count) async {
      await sender.call(
        'send_many',
        args: {'room': room, 'count': count},
        timeout: const Duration(seconds: 180),
      );
    }

    await seed(roomIds[0], 100);
    await seed(roomIds[1], 90);
    await sender.call(
      'media_prepare',
      args: {'label': 'file', 'name': 'fixture.bin', 'bytes': bytes},
    );
    final mixedIds = <String>{};
    for (var index = 0; index < 10; index++) {
      mixedIds.add(
        await sender.call(
          'media_send',
          args: {'room': roomIds[1], 'label': 'file'},
        ) as String,
      );
    }
    await seed(roomIds[2], 49);
    const originalBody = 'Text before its encrypted attachment replacement';
    await sender.call('send', args: {'room': roomIds[2], 'body': originalBody});
    await seed(roomIds[2], 50);
    for (final room in roomIds) {
      await eventually(
        () => sender.call('backup_ready', args: {'room': room}),
        timeout: const Duration(seconds: 120),
      );
    }
    final network = proxy = await FaultProxy.create(
      homeserver.url,
      onRequest: (category) {
        if (counting) {
          requests.update(category, (n) => n + 1, ifAbsent: () => 1);
        }
      },
    );
    final receiver = session = await ChatSession.login(
      homeserver: network.url,
      username: 'alice',
      password: password,
      dataPath: '${root.path}/receiver',
      storeSecret: fixtureSecret(32),
    ).timeout(const Duration(seconds: 90));
    var joined = <String>{};
    rooms = receiver.watchRooms().listen(
      (update) => joined = update.rooms.map((room) => room.id).toSet(),
      onError: (Object error) => streamError = error,
    );
    await eventually(
      () => roomIds.every(joined.contains) || streamError != null,
    );
    _check(streamError == null, 'initial sync failed');
    await receiver
        .recoverKeys(recoveryKey: recovery)
        .timeout(const Duration(seconds: 120));
    _check(
      (await receiver.securityStatus()).verified,
      'receiver is unverified',
    );
    final account = await receiver.sessionRecord();
    await eventually(
      () async =>
          (await sender.call(
            'device_trust',
            args: {'user': account.userId, 'device': account.deviceId},
          ))['signed_by_owner'] ==
          true,
      timeout: const Duration(seconds: 90),
    );

    var subscription = 0;
    Future<List<TimelineMessage>> loadRows(
      String room,
      bool Function(List<TimelineMessage>) ready,
    ) async {
      var values = <TimelineMessage>[];
      var updated = false;
      final id = ++subscription;
      timeline = receiver
          .watchTimeline(roomId: room, subscriptionId: id)
          .listen((update) {
            values = update.messages;
            updated = true;
          }, onError: (Object error) => streamError = error);
      try {
        await eventually(() => updated || streamError != null);
        for (var page = 0; page < 12 && !ready(values); page++) {
          _check(streamError == null, 'timeline prewarm failed');
          await receiver
              .loadEarlier(subscriptionId: id)
              .timeout(const Duration(seconds: 45));
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
        await eventually(
          () => ready(values) || streamError != null,
          timeout: const Duration(seconds: 60),
        );
        _check(
          streamError == null && ready(values),
          'decrypted timeline control failed',
        );
        return values;
      } finally {
        await timeline?.cancel();
        timeline = null;
        await receiver.closeTimeline(subscriptionId: id);
      }
    }

    final originals = await loadRows(
      roomIds[2],
      (rows) =>
          rows.any((row) => row.body == originalBody && row.eventId != null),
    );
    final original = originals.singleWhere((row) => row.body == originalBody);
    _check(
      original.kind == MessageKind.text && original.attachment == null,
      'replacement original was not text',
    );
    final originalId = original.eventId!;
    await seed(roomIds[2], 100);
    final edit = await sender.call(
      'media_edit',
      args: {'room': roomIds[2], 'label': 'file', 'original': originalId},
    ) as String;
    _check(
      await sender.call(
            'event_encrypted',
            args: {'room': roomIds[2], 'event': edit},
          ) ==
          true,
      'replacement is not encrypted',
    );

    Future<RoomMediaPage> gallery(_Case c) => receiver
        .roomMedia(c.room, from: c.from)
        .timeout(const Duration(seconds: 60));
    final newer = await receiver
        .roomMedia(roomIds[2])
        .timeout(const Duration(seconds: 60));
    _check(
      newer.scanned == 100 && newer.nextBatch != null,
      'edited page cursor missing',
    );
    final cases = [
      _Case('text_only', roomIds[0], {}),
      _Case('mixed_10_media', roomIds[1], mixedIds),
      _Case(
        'text_to_media_edit_outside_page',
        roomIds[2],
        {originalId},
        from: newer.nextBatch,
        edit: edit,
      ),
    ];
    final saved = jsonDecode(account.sessionJson) as Map;
    final token = (saved['session'] as Map)['access_token'] as String;
    for (final c in cases) {
      final query = Uri(
        queryParameters: {
          'dir': 'b',
          'limit': '100',
          'filter': jsonEncode({
            'types': ['m.room.message', 'm.room.encrypted'],
          }),
          if (c.from != null) 'from': c.from!,
        },
      ).query;
      final raw = await matrixRequest(
        homeserver.url,
        '/_matrix/client/v3/rooms/${Uri.encodeComponent(c.room)}/messages?$query',
        token: token,
      ) as Map;
      final events = raw['chunk'] as List;
      _check(events.length == 100, 'raw page is not full');
      _check(
        events.every(
          (event) =>
              event['type'] == 'm.room.encrypted' &&
              event['content']['ciphertext'] is String &&
              !((event['content'] as Map).containsKey('body')),
        ),
        'raw page is not encrypted',
      );
      final replacements = events
          .where(
            (event) =>
                event['content']['m.relates_to']?['rel_type'] == 'm.replace',
          )
          .length;
      _check(replacements == 0, 'replacement appeared in measured page');
      c.eventIds = events.map((event) => event['event_id'] as String).toSet();
      _check(
        c.eventIds.length == 100 && c.attachments.every(c.eventIds.contains),
        'canonical roots missing from measured page',
      );
      _check(
        c.edit == null || !c.eventIds.contains(c.edit),
        'edit is not outside page',
      );
      final rows = await loadRows(
        c.room,
        (rows) => c.eventIds.every(
          (id) => rows.any(
            (row) => row.eventId == id && row.kind != MessageKind.missingKeys,
          ),
        ),
      );
      for (final id in c.eventIds) {
        final row = rows.singleWhere((row) => row.eventId == id);
        _check(
          c.attachments.contains(id)
              ? row.attachment?.encrypted == true &&
                    row.attachment?.name == 'fixture.bin'
              : row.kind == MessageKind.text && row.attachment == null,
          'decrypted page content differs from fixture',
        );
      }
      final warm = await gallery(c);
      _validate(c, warm);
      c.revisions = {
        for (final item in warm.items)
          item.eventId: item.attachment.contentRevision,
      };
      controls.add({
        'case': c.name,
        'page_events': 100,
        'original_events': 100,
        'replacement_events': replacements,
        'expected_media': c.attachments.length,
        'all_events_encrypted': true,
        'all_originals_decrypted': true,
        'replacement_outside_page': c.edit != null,
        'cursor': c.from == null
            ? 'latest_stable_fixture'
            : 'pinned_second_page',
      });
      stdout.writeln('Prepared ${c.name}.');
    }
    final editedCase = cases.last;
    final actualBytes = await receiver
        .downloadAttachment(
          roomId: editedCase.room,
          messageId: originalId,
          contentRevision: editedCase.revisions[originalId],
        )
        .timeout(const Duration(seconds: 60));
    _check(
      actualBytes.length == bytes.length &&
          actualBytes.indexed.every((item) => item.$2 == bytes[item.$1]),
      'text-to-media encrypted bytes differ',
    );
    preparation.stop();

    for (final delayMs in [0, 50, 150]) {
      network.latencySeconds = delayMs / 1000;
      for (final c in cases) {
        final samples = <Map<String, Object?>>[];
        for (var index = 0; index < 3; index++) {
          _check(streamError == null, 'sync failed before sample');
          requests.clear();
          final watch = Stopwatch()..start();
          counting = true;
          late final RoomMediaPage page;
          try {
            page = await gallery(c);
          } finally {
            counting = false;
            watch.stop();
          }
          _check(streamError == null, 'sync failed during sample');
          _validate(c, page);
          _check(
            page.items.every(
              (item) =>
                  c.revisions[item.eventId] == item.attachment.contentRevision,
            ),
            'attachment revision changed during measurement',
          );
          _check(
            (requests['media_download'] ?? 0) == 0,
            'metadata fetched media bytes',
          );
          samples.add({
            'sample': index + 1,
            'elapsed_us': watch.elapsedMicroseconds,
            'scanned': page.scanned,
            'items': page.items.length,
            'missing_keys': page.missingKeys,
            'skipped_items': page.skippedItems,
            'http_requests': {
              for (final category in _categories)
                category: requests[category] ?? 0,
            },
          });
        }
        final times =
            samples.map((sample) => sample['elapsed_us'] as int).toList()
              ..sort();
        results.add({
          'case': c.name,
          'added_delay_ms_per_request': delayMs,
          'same_cursor_repeated': true,
          'samples': samples,
          'min_elapsed_us': times.first,
          'median_elapsed_us': times[1],
          'max_elapsed_us': times.last,
        });
        stdout.writeln('Measured ${c.name}, added delay ${delayMs}ms/request.');
      }
    }
    completed = true;
  } catch (error) {
    failureCategory = error is CoreError
        ? error.kind.name
        : error.runtimeType.toString();
    if (error is ToolFailure) stderr.writeln(error.message);
  } finally {
    counting = false;
    if (proxy != null) proxy.latencySeconds = 0;
    Future<void> clean(Future<void> Function() action) async {
      try {
        await action().timeout(const Duration(seconds: 30));
      } catch (_) {
        cleanupFailed = true;
      }
    }

    await clean(() async {
      await timeline?.cancel();
    });
    await clean(() async {
      await rooms?.cancel();
    });
    await clean(() async {
      await session?.shutdown();
    });
    session?.dispose();
    await clean(() async {
      await peer?.close();
    });
    await clean(() async {
      await proxy?.close();
    });
    await clean(() async {
      await server?.stop();
    });
    await clean(() async {
      await root.delete(recursive: true);
    });
  }
  final report = {
    'workload': 'encrypted_gallery_metadata_request_cost',
    'timestamp': DateTime.now().toUtc().toIso8601String(),
    'source_revision': sourceRevision,
    'native_lock': nativeLock,
    'completed': completed && !cleanupFailed,
    'failure_category': ?failureCategory,
    'cleanup_completed': !cleanupFailed,
    'measurement': 'Public ChatSession.roomMedia completion time, not Flutter frame or UI latency. Each fixed delay is added before forwarding each intercepted native HTTP request; it is not a real-world RTT measurement.',
    'network': 'Native receiver requests only. Counts include requests started while roomMedia is timed, including separately reported sync/key traffic. Sender and read-only fixture controls bypass the proxy. No credentials, room IDs, event IDs, cursors or raw events are exported.',
    'warmup': {
      'elapsed_ms': preparation.elapsedMilliseconds,
      'excluded_from_samples': 'Fixture creation, encrypted sends, login, key recovery, trust propagation, raw page controls, timeline pagination/decryption, gallery validation and encrypted byte equality.',
      'cache_state': 'Warm SDK timeline/event/crypto state and one successful metadata call per case. Timeline presentation streams are closed; SDK-owned cached timelines may remain. Each measured call repeats the same history cursor without sending new events.',
    },
    'fixture_controls': controls,
    'results': results,
  };
  await fixturePrivateFile(
    output,
    '${const JsonEncoder.withIndent('  ').convert(report)}\n',
  );
  if (!completed || cleanupFailed) {
    throw const ToolFailure(
      'Media history measurement failed; partial aggregate report written.',
    );
  }
  stdout.writeln('Media history report: ${output.path}');
});

void _validate(_Case c, RoomMediaPage page) {
  _check(
    page.scanned == 100 && page.missingKeys == 0 && page.skippedItems == 0,
    'gallery did not resolve a complete valid page',
  );
  final ids = page.items.map((item) => item.eventId).toSet();
  _check(
    page.items.length == ids.length &&
        ids.length == c.attachments.length &&
        ids.containsAll(c.attachments),
    'canonical gallery identity differs',
  );
  _check(
    page.items.every(
      (item) =>
          item.attachment.encrypted && item.attachment.name == 'fixture.bin',
    ),
    'gallery attachment content differs',
  );
}
