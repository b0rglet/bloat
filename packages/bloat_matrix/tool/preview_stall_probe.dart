/// Reproduces inline image previews that never finish: another user sends a
/// large encrypted photo and Bloat loads it the way the timeline does, while
/// more images arrive and the timeline is reopened. Every load has a deadline,
/// so a stall is reported instead of hanging the run.
///
/// `dart run tool/preview_stall_probe.dart IMAGE [WIDTH] [HEIGHT]`
library;

import 'dart:async';
import 'dart:io';

import 'package:bloat_matrix/bloat_matrix.dart';

// ignore: avoid_relative_lib_imports
import '../../../tool/lib/javascript_client.dart' show JavaScriptClient;
// ignore: avoid_relative_lib_imports
import '../../../tool/lib/matrix_worker.dart' show eventually;
// ignore: avoid_relative_lib_imports
import '../../../tool/lib/tool_runtime.dart';
import '../../../tool/matrix_fixture.dart';

const deadline = Duration(seconds: 150);

Future<void> main(List<String> args) => toolMain(() async {
  if (args.isEmpty) throw const ToolFailure('Pass the image to send.');
  final image = File(args[0]).absolute.path;
  final width = args.length > 1 ? int.parse(args[1]) : 3264;
  final height = args.length > 2 ? int.parse(args[2]) : 2448;
  final size = File(image).lengthSync();
  final root = await Directory.systemTemp.createTemp('bloat-preview-stall-');
  LocalMatrixServer? server;
  ChatSession? bloat;
  JavaScriptClient? alice;
  final subscriptions = <StreamSubscription<dynamic>>[];
  final stalls = <String>[];
  try {
    server = await LocalMatrixServer.create(Directory('${root.path}/server'));
    await server.start();
    final password = fixtureSecret(24);
    for (final user in ['alice', 'bob']) {
      await server.register(user, password);
    }
    final peer = alice = await JavaScriptClient.start();
    await peer.call(
      'login',
      args: {'server': server.url, 'user': 'alice', 'password': password},
    );
    await peer.call(
      'bootstrap',
      args: {'password': password, 'passphrase': fixtureSecret(24)},
    );
    final session = bloat = await ChatSession.login(
      homeserver: server.url,
      username: 'bob',
      password: password,
      dataPath: '${root.path}/bloat',
      storeSecret: fixtureSecret(32),
    );
    Object? failure;
    var invited = <String>{}, joined = <String>{};
    subscriptions.add(
      session.watchRooms().listen((u) {
        joined = {for (final r in u.rooms) r.id};
        invited = {for (final r in u.invitations) r.id};
      }, onError: (Object e) => failure = e),
    );
    final room =
        await peer.call('create_room', args: {'name': 'Photos'}) as String;
    await peer.call(
      'invite',
      args: {'room': room, 'user': (await session.sessionRecord()).userId},
    );
    await eventually(() => invited.contains(room) || failure != null);
    await session.acceptInvitation(roomId: room);
    await eventually(() => joined.contains(room) || failure != null);
    if (failure != null) throw ToolFailure('Room sync failed: $failure');
    await peer.call('send', args: {'room': room, 'body': 'hi'});

    // The timeline, as the app opens it for the selected conversation. Each
    // reopen uses a newer subscription, as switching rooms does.
    var subscription = 0;
    List<TimelineMessage> live = [];
    StreamSubscription<TimelineUpdate>? timeline;
    Future<void> open() async {
      await timeline?.cancel();
      final id = ++subscription;
      timeline = session
          .watchTimeline(roomId: room, subscriptionId: id)
          .listen((u) => live = u.messages, onError: (Object e) => failure = e);
    }

    await open();
    await eventually(() => live.any((m) => m.body == 'hi'));

    Future<Duration?> preview(TimelineMessage message, String label) async {
      final clock = Stopwatch()..start();
      try {
        final bytes = await session
            .downloadAttachment(
              roomId: room,
              messageId: message.id,
              contentRevision: message.attachment!.contentRevision,
            )
            .timeout(deadline);
        if (bytes.length != message.attachment!.size) {
          throw ToolFailure('$label returned ${bytes.length} bytes.');
        }
        stdout.writeln('ok    $label in ${clock.elapsedMilliseconds} ms');
        return clock.elapsed;
      } on TimeoutException {
        stalls.add(label);
        stdout.writeln('STALL $label: no reply after ${deadline.inSeconds} s');
        return null;
      } on CoreError catch (error) {
        stdout.writeln('error $label: ${error.kind.name} ${error.message}');
        return clock.elapsed;
      }
    }

    var sent = 0;
    Future<TimelineMessage> send(String name, {String? path}) async {
      final label = 'image-${++sent}';
      await peer.call(
        'media_image',
        args: {
          'label': label,
          'path': path ?? image,
          'name': name,
          'w': width,
          'h': height,
        },
        timeout: const Duration(seconds: 180),
      );
      final event = await peer.call(
        'media_send',
        args: {'room': room, 'label': label},
      ) as String;
      return (await eventually<TimelineMessage?>(
        () => live
            .where((m) => m.eventId == event && m.attachment != null)
            .firstOrNull,
        timeout: const Duration(seconds: 90),
      ))!;
    }

    // 1. The chat: a large photo, previewed as soon as it appears, and the
    // same photo again 14 seconds later while the first may still load.
    final first = await send('12332.jpg');
    final firstLoad = preview(first, '1 large photo on arrival');
    await Future<void>.delayed(const Duration(seconds: 14));
    final second = await send('12332-again.jpg');
    await Future.wait([firstLoad, preview(second, '1 second copy')]);

    // 2. Reopening the conversation loads each preview again.
    await open();
    await eventually(() => live.any((m) => m.eventId == first.eventId));
    await Future.wait([
      preview(first, '2 large photo after reopening'),
      preview(second, '2 second copy after reopening'),
    ]);

    // 3. Several previews at once, more than the two download slots.
    final batch = [for (var i = 0; i < 5; i++) await send('batch-$i.jpg')];
    await Future.wait([
      for (final (i, m) in batch.indexed) preview(m, '3 parallel $i'),
    ]);

    // 4. Reopen while previews are still loading, as a quick room switch
    // does, then load them all again.
    final racing = [for (final m in batch) preview(m, '4 before switch')];
    await open();
    await Future.wait([
      ...racing,
      for (final m in batch) preview(m, '4 after switch'),
    ]);

    // 5. A photo that arrives while a timeline reopen is in progress.
    final opening = open();
    final late = await send('late.jpg');
    await opening;
    await preview(late, '5 arrived during reopen');

    stdout.writeln(
      stalls.isEmpty
          ? 'NO STALL in ${size ~/ 1024} KiB image previews'
          : 'STALLED: ${stalls.join(', ')}',
    );
    if (stalls.isNotEmpty) exitCode = 3;
  } finally {
    for (final s in subscriptions) {
      await s.cancel();
    }
    await alice?.close();
    await bloat?.shutdown().timeout(
      const Duration(seconds: 30),
      onTimeout: () {},
    );
    await server?.stop();
    await root.delete(recursive: true).catchError((Object _) => root);
  }
});
