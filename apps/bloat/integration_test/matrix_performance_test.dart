import 'package:bloat/dev/fixture_credentials.dart';

import 'dart:async';
import 'dart:convert';
import 'dart:developer' as developer;
import 'dart:io';
import 'dart:ui' show FrameTiming;

import 'package:bloat/app/bloat_app.dart';
import 'package:bloat/app/desktop_shell.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/native_backend.dart';
import 'package:bloat/platform/desktop_services.dart';
import 'package:bloat/platform/session_vault.dart';
import 'package:flutter/foundation.dart';
import 'package:bloat/app/native_widgets.dart';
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

void main() {
  WidgetController.hitTestWarningShouldBeFatal = true;
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;
  testWidgets('real encrypted macOS performance and memory soak', (
    tester,
  ) async {
    expect(kProfileMode, isTrue);
    final config = await fixtureEnvironment();
    final server = config['BLOAT_TEST_SERVER']!;
    expect(server.startsWith('http://127.0.0.1:'), isTrue);
    final run = config['BLOAT_TEST_RUN']!;
    final preparing = config['BLOAT_PROFILE_STAGE'] == 'prepare';
    final profileRoot = Directory(
      '${(await getApplicationSupportDirectory()).path}/profile',
    );
    if (preparing && await profileRoot.exists()) {
      await for (final entry in profileRoot.list()) {
        final oldRun = entry.uri.pathSegments.where((s) => s.isNotEmpty).last;
        if (entry is! Directory ||
            oldRun == run ||
            !RegExp(r'^[a-f0-9]{16}$').hasMatch(oldRun)) {
          continue;
        }
        final oldVault = SessionVault(namespace: 'bloat.profile.$oldRun');
        await oldVault.delete();
        final accounts = Directory('${entry.path}/accounts');
        if (await accounts.exists()) {
          await for (final account in accounts.list()) {
            final id = account.uri.pathSegments.where((s) => s.isNotEmpty).last;
            if (RegExp(r'^[a-f0-9]{32}$').hasMatch(id)) {
              await oldVault.deleteArchivedStoreKey(id);
            }
          }
        }
        await entry.delete(recursive: true);
      }
    }
    final root = '${profileRoot.path}/$run';
    final vault = SessionVault(namespace: 'bloat.profile.$run');
    final desktop = _ProfileDesktop();
    const soakSeconds = int.fromEnvironment(
      'BLOAT_PROFILE_SOAK_SECONDS',
      defaultValue: 1800,
    );
    const idleSeconds = int.fromEnvironment(
      'BLOAT_PROFILE_IDLE_SECONDS',
      defaultValue: 300,
    );
    final frames = <String, List<(int, int)>>{};
    final intervals = <Map<String, Object>>[];
    final metrics = <String, Object>{};
    final coldSwitches = <double>[];
    final warmSwitches = <double>[];
    var phase = 'setup';
    void collect(List<FrameTiming> values) {
      final target = frames.putIfAbsent(phase, () => []);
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
      final deadline = DateTime.now().add(const Duration(seconds: 90));
      while (!predicate() && DateTime.now().isBefore(deadline)) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(predicate(), isTrue, reason: reason);
    }

    Future<void> control(String path, Map<String, Object> body) async {
      final client = HttpClient();
      try {
        final request = await client.postUrl(
          Uri.parse('$server/__bloat_test__/$path'),
        );
        request.headers.set(
          'X-Bloat-Test-Control',
          config['BLOAT_TEST_CONTROL']!,
        );
        request.headers.contentType = ContentType.json;
        final encoded = utf8.encode(jsonEncode(body));
        request.contentLength = encoded.length;
        request.add(encoded);
        final response = await request.close();
        expect(response.statusCode, 200);
        await response.drain<void>();
      } finally {
        client.close(force: true);
      }
    }

    Future<void> measure(String name, Future<void> Function() body) async {
      phase = name;
      debugPrint('Encrypted profile phase: $name');
      final begin = DateTime.now().toUtc();
      final micros = developer.Timeline.now;
      try {
        await body();
        await tester.pump(const Duration(seconds: 1));
      } finally {
        intervals.add({
          'phase': name,
          'start': begin.toIso8601String(),
          'end': DateTime.now().toUtc().toIso8601String(),
          'start_micros': micros,
          'end_micros': developer.Timeline.now,
        });
      }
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
            controller!.rooms.value.length >= 3 &&
            controller!.connection.value == ConnectionStatus.online,
        'encrypted room list and online sync',
      );
      await controller!.selectRoom(
        controller!.rooms.value.firstWhere(
          (room) => room.id == config['BLOAT_TEST_ROOM'],
        ),
      );
      await until(
        () =>
            !controller!.timeline.value.loading &&
            controller!.timeline.value.messages.isNotEmpty,
        'decrypted persisted timeline',
      );
      if (!preparing) {
        await until(
          () => controller!.timeline.value.messages.any(
            (m) =>
                m.body.startsWith('Encrypted fixture') ||
                m.body.startsWith('Local encrypted'),
          ),
          'decrypted fixture text from the persisted SDK cache',
        );
      }
      await tester.pumpAndSettle();
    }

    try {
      final coldRestore = Stopwatch()..start();
      backend = preparing
          ? await NativeBackend.login(
              homeserver: server,
              username: 'alice',
              password: config['BLOAT_TEST_PASSWORD']!,
              vault: vault,
              storageRoot: root,
            )
          : await NativeBackend.restore(vault: vault, storageRoot: root);
      expect(backend, isNotNull);
      await attach(preparing ? 'prepare' : 'fresh-process-restore');
      if (preparing) {
        await backend!.recoverKeys(config['BLOAT_TEST_ALICE_RECOVERY']!);
        await until(
          () => controller!.timeline.value.messages.any(
            (m) =>
                m.body.startsWith('Encrypted fixture') ||
                m.body.startsWith('Local encrypted'),
          ),
          'recovered encrypted history before preparing the cached account',
        );
        completed = true;
        return;
      }
      metrics['fresh_process_cached_restore_to_decrypted_timeline_ms'] =
          coldRestore.elapsedMicroseconds / 1000;
      await measure('encrypted_history_and_switch', () async {
        for (var i = 0; i < 12; i++) {
          final switching = Stopwatch()..start();
          await controller!.selectRoom(controller!.rooms.value[i % 3]);
          await until(
            () =>
                !controller!.timeline.value.loading &&
                controller!.timeline.value.messages.isNotEmpty,
            'room timeline',
          );
          await tester.pump();
          coldSwitches.add(switching.elapsedMicroseconds / 1000);
          await controller!.loadEarlier();
          await tester.pumpAndSettle();
        }
      });
      final input = find.byKey(const ValueKey('message-input'));
      final viewport = find.byKey(const ValueKey('timeline-viewport'));
      await measure('encrypted_burst_typing_scrolling', () async {
        var batches = 0;
        final watch = Stopwatch()..start();
        while (watch.elapsed < const Duration(seconds: 30)) {
          await control('room', {
            'count': 10,
            'room': controller!.selection.value!.id,
          });
          batches++;
          await tester.enterText(
            input,
            'Typing while decrypting ${watch.elapsedMilliseconds}',
          );
          await tester.timedDrag(
            viewport,
            const Offset(0, 160),
            const Duration(milliseconds: 250),
          );
          await tester.timedDrag(
            viewport,
            const Offset(0, -160),
            const Duration(milliseconds: 250),
          );
          await tester.pump(const Duration(milliseconds: 100));
        }
        metrics['peer_messages_queued_in_burst'] = batches * 10;
        expect(
          controller!.timeline.value.messages.length,
          lessThanOrEqualTo(500),
        );
        expect(
          controller!.timeline.value.messages.any(
            (m) => m.body.startsWith('Encrypted fixture traffic'),
          ),
          isTrue,
        );
      });
      await measure('offline_queue_and_reconnect', () async {
        await control('network', {'online': false});
        await backend!.sendText(
          controller!.selection.value!.id,
          'Encrypted reconnect fixture',
        );
        await until(
          () => controller!.timeline.value.messages.any(
            (m) =>
                m.body == 'Encrypted reconnect fixture' &&
                m.status != SendStatus.sent,
          ),
          'durable offline local echo',
        );
        await tester.pump(const Duration(seconds: 10));
        final reconnect = Stopwatch()..start();
        await control('network', {'online': true});
        await until(
          () =>
              controller!.connection.value == ConnectionStatus.online &&
              controller!.timeline.value.messages.any(
                (m) =>
                    m.body == 'Encrypted reconnect fixture' &&
                    m.status == SendStatus.sent,
              ),
          'reconnected queued encrypted send',
        );
        metrics['reconnect_and_ack_ms'] = reconnect.elapsedMicroseconds / 1000;
      });
      await measure('cached_session_restore', () async {
        final old = controller!;
        await tester.pumpWidget(const SizedBox.shrink());
        await old.dispose();
        final restore = Stopwatch()..start();
        backend = await NativeBackend.restore(vault: vault, storageRoot: root);
        expect(backend, isNotNull);
        await attach('restored');
        metrics['cached_restore_to_decrypted_timeline_ms'] =
            restore.elapsedMicroseconds / 1000;
      });
      await measure('encrypted_switch_scroll_memory_soak', () async {
        final watch = Stopwatch()..start();
        var cycles = 0;
        while (watch.elapsed.inSeconds < soakSeconds) {
          final switching = Stopwatch()..start();
          await controller!.selectRoom(controller!.rooms.value[cycles++ % 3]);
          await until(
            () =>
                !controller!.timeline.value.loading &&
                controller!.timeline.value.messages.isNotEmpty,
            'soak room switch',
          );
          await tester.pump();
          warmSwitches.add(switching.elapsedMicroseconds / 1000);
          await controller!.loadEarlier();
          if (cycles % 10 == 0) {
            await control('room', {
              'count': 10,
              'room': controller!.selection.value!.id,
            });
          }
          await tester.drag(viewport, const Offset(0, 180));
          await tester.pump(const Duration(milliseconds: 500));
          await tester.drag(viewport, const Offset(0, -180));
          await tester.pump(const Duration(milliseconds: 500));
          expect(
            controller!.timeline.value.messages.length,
            lessThanOrEqualTo(500),
          );
          if (cycles % 30 == 0) {
            debugPrint(
              'Encrypted soak elapsed: ${watch.elapsed.inSeconds}s; cycles: $cycles',
            );
          }
        }
        metrics['soak_cycles'] = cycles;
      });
      await tester.enterText(input, '');
      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pumpAndSettle();
      await measure(
        'idle',
        () async => Future<void>.delayed(const Duration(seconds: idleSeconds)),
      );
      completed = true;
    } finally {
      binding.removeTimingsCallback(collect);
      binding.reportData = {
        'schema': 1,
        'mode': 'profile',
        'workload': 'real_encrypted_matrix',
        'frame_policy': 'fullyLive',
        'completed': completed,
        'stage': preparing ? 'prepare' : 'measure',
        'pid': pid,
        'started': started.toIso8601String(),
        'finished': DateTime.now().toUtc().toIso8601String(),
        'soak_seconds': soakSeconds,
        'idle_seconds': idleSeconds,
        'display_refresh_hz': tester.view.display.refreshRate,
        'window_logical_width':
            tester.view.physicalSize.width / tester.view.devicePixelRatio,
        'window_logical_height':
            tester.view.physicalSize.height / tester.view.devicePixelRatio,
        'frames': {
          for (final entry in frames.entries) entry.key: _frames(entry.value),
        },
        'intervals': intervals,
        'cold_room_switch_ms': _summary(coldSwitches),
        'warm_room_switch_ms': _summary(warmSwitches),
        ...metrics,
      };
      await control('network', {'online': true});
      await tester.pumpWidget(const SizedBox.shrink());
      await controller?.dispose();
      if (!preparing || !completed) {
        await backend?.logout();
        if (backend != null) {
          await vault.deleteArchivedStoreKey(backend!.notificationAccountId);
        }
        await vault.delete();
        if (await Directory(root).exists()) {
          await Directory(root).delete(recursive: true);
        }
      }
    }
  }, timeout: const Timeout(Duration(hours: 2)));
}

Map<String, num> _summary(List<double> values) {
  if (values.isEmpty) return {'count': 0};
  final sorted = values.toList()..sort();
  double percentile(double p) => sorted[((sorted.length - 1) * p).ceil()];
  return {
    'count': sorted.length,
    'p50': percentile(.5),
    'p95': percentile(.95),
    'p99': percentile(.99),
    'max': sorted.last,
  };
}

Map<String, Object> _frames(List<(int, int)> values) => {
  'build_ms': _summary(values.map((v) => v.$1 / 1000).toList()),
  'raster_ms': _summary(values.map((v) => v.$2 / 1000).toList()),
  'over_16_667_ms': values.where((v) => v.$1 > 16667 || v.$2 > 16667).length,
};
