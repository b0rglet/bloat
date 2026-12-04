// Room switching and thread opening on a busy encrypted account. Run through
// `dart tool/profile_navigation.dart`, which provisions the disposable server.
import 'dart:async';
import 'dart:convert';
import 'dart:developer' as developer;
import 'dart:io';
import 'dart:ui' show FrameTiming;

import 'package:bloat/app/bloat_app.dart';
import 'package:bloat/app/desktop_shell.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/native_backend.dart';
import 'package:bloat/dev/fixture_credentials.dart';
import 'package:bloat/dev/performance_histogram.dart';
import 'package:bloat/platform/desktop_services.dart';
import 'package:bloat/platform/session_vault.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';

// Suppress OS alerts and leave the user's desktop preferences untouched.
class _ProfileDesktop extends DesktopServices {
  @override
  Stream<DesktopEvent> get events => const Stream.empty();
  @override
  Future<bool> windowFocused() async => true;
  @override
  Future<DesktopStatus> status() async => const DesktopStatus(focused: true);
  @override
  Future<T?> invoke<T>(String method, [Map<String, dynamic>? args]) async =>
      method == 'takeOpens' ? <Object>[] as T : null;
}

const _threadReplies = 40;

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;
  testWidgets('room switching and threads on a busy encrypted account', (
    tester,
  ) async {
    expect(kProfileMode, isTrue);
    final config = await fixtureEnvironment(profileFixture: true);
    final server = config['BLOAT_TEST_SERVER']!;
    expect(validFixtureServer(server), isTrue);
    final run = config['BLOAT_TEST_RUN']!;
    final preparing = config['BLOAT_PROFILE_STAGE'] == 'prepare';
    final roomCount = int.parse(config['BLOAT_TEST_NAV_ROOMS']!);
    final heavyRooms = int.parse(config['BLOAT_TEST_NAV_HEAVY_ROOMS']!);
    final threadRoot = config['BLOAT_TEST_NAV_THREAD_ROOT']!;
    final profileRoot = Directory(
      '${(await getApplicationSupportDirectory()).path}/navigation',
    );
    // Other runs' Keychain entries are left alone: an entry made by a build
    // with another code signature would make macOS prompt to delete it.
    final root = '${profileRoot.path}/$run';
    final vault = SessionVault(namespace: 'bloat.navigation.$run');
    final desktop = _ProfileDesktop();
    final frames = <String, FramePerformanceHistogram>{};
    final intervals = <Map<String, Object>>[];
    final metrics = <String, Object>{};
    final switches = <Map<String, Object?>>[];
    final threads = <Map<String, Object?>>[];
    var phase = 'setup';
    void collect(List<FrameTiming> values) {
      final target = frames.putIfAbsent(phase, FramePerformanceHistogram.new);
      for (final value in values) {
        target.add((
          value.buildDuration.inMicroseconds,
          value.rasterDuration.inMicroseconds,
        ));
      }
    }

    binding.addTimingsCallback(collect);
    NativeBackend? backend;
    ChatController? controller;
    var completed = false;
    final started = DateTime.now().toUtc();
    Future<void> until(bool Function() predicate, String reason) async {
      final deadline = DateTime.now().add(const Duration(seconds: 120));
      while (!predicate() && DateTime.now().isBefore(deadline)) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(predicate(), isTrue, reason: reason);
    }

    Future<Map<String, dynamic>> control(Map<String, Object> body) async {
      final client = HttpClient();
      try {
        final request = await client.postUrl(
          Uri.parse('$server/__bloat_test__/room'),
        );
        request.headers.set(
          'X-Bloat-Test-Control',
          config['BLOAT_TEST_CONTROL']!,
        );
        request.headers.contentType = ContentType.json;
        final encoded = utf8.encode(jsonEncode(body));
        request.contentLength = encoded.length;
        request.add(encoded);
        final response = await request.close().timeout(
          const Duration(seconds: 90),
        );
        // A plain check: traffic runs while frames are pumping, and a
        // test-framework expectation then would conflict with the pump.
        if (response.statusCode != 200) {
          throw StateError('Fixture control failed: ${response.statusCode}');
        }
        return (jsonDecode(await utf8.decodeStream(response)) as Map)
            .cast<String, dynamic>();
      } finally {
        client.close(force: true);
      }
    }

    /// The median wait for an empty frame: one display refresh while the
    /// window is visible. macOS throttles a covered window or locked screen
    /// to a few frames per second, and every latency measured meanwhile is
    /// then mostly that wait.
    Future<double> frameWait() async {
      final waits = <double>[];
      for (var index = 0; index < 10; index++) {
        final watch = Stopwatch()..start();
        await tester.pump();
        waits.add(watch.elapsedMicroseconds / 1000);
      }
      waits.sort();
      return waits[waits.length ~/ 2];
    }

    Future<void> measure(String name, Future<void> Function() body) async {
      phase = name;
      debugPrint('Navigation phase: $name');
      final before = await frameWait();
      final begin = DateTime.now().toUtc();
      final micros = developer.Timeline.now;
      try {
        await body();
        await tester.pump(const Duration(milliseconds: 500));
      } finally {
        intervals.add({
          'phase': name,
          'start': begin.toIso8601String(),
          'end': DateTime.now().toUtc().toIso8601String(),
          'start_micros': micros,
          'end_micros': developer.Timeline.now,
          'frame_wait_ms': {'before': before, 'after': await frameWait()},
        });
      }
    }

    double ms(Stopwatch watch) => watch.elapsedMicroseconds / 1000;

    /// Follows a timeline from a navigation until it is idle for half a
    /// second: the first live messages, when they replace the cached copy
    /// on screen, history pages and the settled count.
    Future<Map<String, Object?>> follow(
      ValueListenable<TimelineState> timeline,
      Stopwatch watch, {
      int Function(TimelineState)? count,
    }) async {
      final counted = count ?? (TimelineState s) => s.messages.length;
      double? paint, shown;
      var quiet = 0.0, pages = 0, wasPaging = false;
      final atPaint = <String, int>{};
      while (watch.elapsed < const Duration(seconds: 30)) {
        await tester.pump(const Duration(milliseconds: 8));
        final state = timeline.value;
        final busy =
            state.loading || state.loadingEarlier || state.awaitingHistory;
        if (state.loadingEarlier && !wasPaging) pages++;
        wasPaging = state.loadingEarlier;
        if (paint == null && !state.loading && state.messages.isNotEmpty) {
          paint = ms(watch);
          atPaint['count'] = counted(state);
          quiet = paint;
        }
        if (shown == null &&
            !state.loading &&
            !state.awaitingHistory &&
            state.messages.isNotEmpty) {
          shown = ms(watch);
          atPaint['shown'] = counted(state);
        }
        if (busy || paint == null) {
          quiet = ms(watch);
        } else if (ms(watch) - quiet >= 500) {
          break;
        }
      }
      return {
        'first_paint_ms': paint,
        'count_at_paint': atPaint['count'],
        'live_shown_ms': shown,
        'count_at_live_shown': atPaint['shown'],
        'settled_ms': quiet,
        'count_settled': counted(timeline.value),
        'history_pages_seen': pages,
        'can_load_earlier': timeline.value.canLoadEarlier,
        'error': timeline.value.error,
      };
    }

    Future<void> attach(String key) async {
      await tester.pumpWidget(
        BloatApp(
          key: ValueKey(key),
          initialBackend: backend,
          desktopServices: desktop,
        ),
      );
      await until(
        () => find.byType(DesktopShell).evaluate().isNotEmpty,
        'restored desktop shell',
      );
      controller = tester
          .widget<DesktopShell>(find.byType(DesktopShell))
          .controller;
      await until(
        () =>
            controller!.rooms.value.length >= roomCount &&
            controller!.connection.value == ConnectionStatus.online,
        'navigation rooms and online sync',
      );
    }

    // Room 0 is the fixture's first room; the others are named by index, so
    // rooms 0 to 3 are always the long ones.
    ChatRoom roomAt(int index) {
      final number = index % roomCount;
      return controller!.rooms.value.firstWhere(
        (room) => number == 0
            ? room.id == config['BLOAT_TEST_ROOM']
            : room.name == 'Navigation room $number',
      );
    }

    int replies(TimelineState state) =>
        state.messages.where((m) => m.eventId != threadRoot).length;

    Future<Map<String, Object?>> switchTo(int index, String visit) async {
      final watch = Stopwatch()..start();
      unawaited(controller!.selectRoom(roomAt(index)));
      final result = await follow(controller!.timeline, watch);
      return {'room': index, 'visit': visit, ...result};
    }

    /// Pages a room back to the 500-message window, as a reader scrolling up.
    Future<Map<String, Object?>> deepen(int index) async {
      final watch = Stopwatch()..start();
      await controller!.selectRoom(roomAt(index));
      await follow(controller!.timeline, Stopwatch()..start());
      var pages = 0;
      while (controller!.timeline.value.messages.length < 500 &&
          controller!.timeline.value.canLoadEarlier &&
          pages < 40) {
        await controller!.loadEarlier();
        await tester.pump();
        pages++;
      }
      return {
        'room': index,
        'ms': ms(watch),
        'pages': pages,
        'messages': controller!.timeline.value.messages.length,
      };
    }

    try {
      if (preparing) {
        void step(String name) => debugPrint('Navigation prepare: $name');
        step('login');
        backend = await NativeBackend.login(
          homeserver: server,
          username: 'alice',
          password: config['BLOAT_TEST_PASSWORD']!,
          vault: vault,
          storageRoot: root,
        );
        step('attach');
        await attach('prepare');
        step('recover keys');
        await backend.recoverKeys(config['BLOAT_TEST_ALICE_RECOVERY']!);
        step('select first room');
        await controller!.selectRoom(roomAt(0));
        await until(
          () => controller!.timeline.value.messages.any(
            (m) =>
                m.body.startsWith('Navigation fixture') ||
                m.body.startsWith('Status '),
          ),
          'decrypted seeded history',
        );
        step('decrypted history');
        // Replies reach this device through sync, two at a time.
        for (var sent = 0; sent < _threadReplies; sent += 2) {
          step('thread replies $sent');
          await control({'action': 'thread_replies', 'count': 2});
          await tester.pump(const Duration(milliseconds: 700));
        }
        step('decorations');
        await control({'action': 'thread_decorations'});
        step('waiting for synced replies');
        await until(
          () => controller!.timeline.value.messages.any(
            (m) =>
                m.eventId == threadRoot && m.threadReplyCount >= _threadReplies,
          ),
          'every thread reply synced',
        );
        // Visit every room once, as a reader of this account would have,
        // and read the long rooms back to their full window.
        for (var index = 0; index < roomCount; index++) {
          step('visit $index');
          await switchTo(index, 'prepare');
        }
        for (var index = 0; index < heavyRooms; index++) {
          step('read back room $index');
          await deepen(index);
        }
        await tester.pump(const Duration(seconds: 3));
        completed = true;
        return;
      }
      await control({'action': 'latency', 'ms': 60});
      final restore = Stopwatch()..start();
      backend = await NativeBackend.restore(vault: vault, storageRoot: root);
      expect(backend, isNotNull);
      await attach('measure');
      metrics['restore_to_rooms_ms'] = ms(restore);
      await control({'action': 'counters', 'reset': true});
      await measure('first_visits', () async {
        for (var index = 0; index < roomCount; index++) {
          switches.add(await switchTo(index, 'first'));
        }
      });
      metrics['first_visit_requests'] = await control({
        'action': 'counters',
        'reset': true,
      });
      final deep = <Map<String, Object?>>[];
      await measure('deep_history', () async {
        for (var index = 0; index < heavyRooms; index++) {
          deep.add(await deepen(index));
        }
      });
      metrics['deep_history'] = deep;
      metrics['deep_history_requests'] = await control({
        'action': 'counters',
        'reset': true,
      });
      await measure('returns', () async {
        for (var cycle = 0; cycle < 2; cycle++) {
          for (var index = 0; index < roomCount; index++) {
            switches.add(await switchTo(index, 'return'));
          }
        }
      });
      metrics['return_requests'] = await control({
        'action': 'counters',
        'reset': true,
      });
      // Keep only the open room loaded, so each return reopens its history
      // from storage, as for a room outside the few kept ready.
      await backend!.setWarmRooms(1);
      await measure('cold_returns', () async {
        for (var cycle = 0; cycle < 2; cycle++) {
          for (var index = 0; index < heavyRooms; index++) {
            switches.add(await switchTo(index, 'cold'));
          }
        }
      });
      await backend.setWarmRooms(10);
      metrics['cold_return_requests'] = await control({
        'action': 'counters',
        'reset': true,
      });
      Future<Map<String, Object?>> openThread(String visit) async {
        final room = roomAt(0);
        await controller!.closeThread();
        await controller!.selectRoom(room);
        await follow(controller!.timeline, Stopwatch()..start());
        await control({'action': 'counters', 'reset': true});
        final watch = Stopwatch()..start();
        unawaited(controller!.openThread(room, threadRoot));
        await until(() => controller!.threadPanel.value != null, 'thread pane');
        final pane = controller!.threadPanel.value!;
        final automatic = await follow(pane.timeline, watch, count: replies);
        // Then do what a reader does: press Load history until it is all
        // there, timing each press.
        final presses = <double>[];
        while (replies(pane.timeline.value) < _threadReplies &&
            pane.timeline.value.canLoadEarlier &&
            presses.length < 40) {
          final press = Stopwatch()..start();
          await pane.loadEarlier();
          await follow(pane.timeline, Stopwatch()..start(), count: replies);
          presses.add(ms(press));
        }
        return {
          'visit': visit,
          'automatic': automatic,
          'presses_to_complete': presses.length,
          'press_ms': presses,
          'replies_shown': replies(pane.timeline.value),
          'complete_ms': ms(watch),
          'requests': await control({'action': 'counters', 'reset': true}),
        };
      }

      await measure('thread_first_open', () async {
        threads.add(await openThread('first'));
      });
      await measure('thread_reopen', () async {
        threads.add(await openThread('reopen'));
      });
      await controller!.closeThread();
      await measure('typing', () async {
        await controller!.selectRoom(roomAt(1));
        await follow(controller!.timeline, Stopwatch()..start());
        final input = find.byKey(const ValueKey('message-input'));
        await tester.tap(input);
        const text =
            'Ths is a quick tset of typing speed whlie the room is open';
        final keys = <double>[];
        for (var length = 1; length <= text.length; length++) {
          final key = Stopwatch()..start();
          await tester.enterText(input, text.substring(0, length));
          await tester.pump();
          keys.add(ms(key));
        }
        metrics['keystroke_ms'] = _summary(keys);
        await tester.enterText(input, '');
        await tester.pump();
      });
      await measure('switches_with_traffic', () async {
        for (var index = 0; index < roomCount; index++) {
          unawaited(control({'action': 'traffic', 'count': 4}));
          switches.add(await switchTo(index, 'traffic'));
        }
      });
      completed = true;
    } finally {
      binding.removeTimingsCallback(collect);
      Map<String, Object> summarise(String visit, String key) => _summary([
        for (final value in switches.where((s) => s['visit'] == visit))
          if (value[key] case final num n) n.toDouble(),
      ]);
      binding.reportData = {
        'schema': 1,
        'mode': 'profile',
        'workload': 'navigation',
        'frame_policy': 'fullyLive',
        'completed': completed,
        'stage': preparing ? 'prepare' : 'measure',
        'pid': pid,
        'started': started.toIso8601String(),
        'finished': DateTime.now().toUtc().toIso8601String(),
        'latency_ms': preparing ? 0 : 60,
        'rooms': roomCount,
        'frames': {
          for (final entry in frames.entries) entry.key: entry.value.report(),
        },
        'intervals': intervals,
        'switch_summary': {
          for (final visit in ['first', 'return', 'cold', 'traffic'])
            visit: {
              'first_paint_ms': summarise(visit, 'first_paint_ms'),
              'live_shown_ms': summarise(visit, 'live_shown_ms'),
              'settled_ms': summarise(visit, 'settled_ms'),
            },
        },
        'switches': switches,
        'threads': threads,
        ...metrics,
      };
      await tester.pumpWidget(const SizedBox.shrink());
      await controller?.dispose();
      if (!preparing || !completed) {
        await backend?.logout();
        if (backend != null) {
          await vault.deleteArchivedStoreKey(backend.notificationAccountId);
        }
        await vault.delete();
        if (await Directory(root).exists()) {
          await Directory(root).delete(recursive: true);
        }
      }
    }
  }, timeout: const Timeout(Duration(minutes: 40)));
}

Map<String, Object> _summary(List<double> values) {
  if (values.isEmpty) return {'count': 0};
  final sorted = values.toList()..sort();
  double percentile(double p) => sorted[((sorted.length - 1) * p).ceil()];
  return {
    'count': sorted.length,
    'p50': percentile(.5),
    'p90': percentile(.9),
    'max': sorted.last,
  };
}
