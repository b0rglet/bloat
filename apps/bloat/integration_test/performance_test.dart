import 'dart:async';

import 'package:bloat/dev/performance_histogram.dart';

import 'dart:developer' as developer;
import 'dart:io';
import 'dart:ui' show FramePhase, FrameTiming;

import 'package:bloat/app/bloat_app.dart';
import 'package:bloat/app/desktop_shell.dart';
import 'package:bloat/core/preview_backend.dart';
import 'package:flutter/foundation.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

// A repeatable whole-process UI baseline. No Matrix account or network traffic.
// Real encrypted sync and media must be measured with additional workloads.
void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('macOS profile fixture', (tester) async {
    expect(kProfileMode, isTrue, reason: 'Use tool/profile_macos.sh.');
    const soakSeconds = int.fromEnvironment(
      'BLOAT_PROFILE_SOAK_SECONDS',
      defaultValue: 60,
    );
    const idleSeconds = int.fromEnvironment(
      'BLOAT_PROFILE_IDLE_SECONDS',
      defaultValue: 30,
    );
    final phases = <String, FramePerformanceHistogram>{};
    final intervals = <Map<String, Object>>[];
    final slowFrames = <Map<String, Object>>[];
    var phase = 'launch';
    void collect(List<FrameTiming> timings) {
      final samples = phases.putIfAbsent(phase, FramePerformanceHistogram.new);
      for (final timing in timings) {
        samples.add((
          timing.buildDuration.inMicroseconds,
          timing.rasterDuration.inMicroseconds,
        ));
        if (timing.buildDuration.inMicroseconds > 16667) {
          slowFrames.add({
            'phase': phase,
            'frame': timing.frameNumber,
            'start_micros': timing.timestampInMicroseconds(
              FramePhase.buildStart,
            ),
            'end_micros': timing.timestampInMicroseconds(
              FramePhase.buildFinish,
            ),
            'build_micros': timing.buildDuration.inMicroseconds,
          });
          slowFrames.sort(
            (a, b) =>
                (b['build_micros'] as int).compareTo(a['build_micros'] as int),
          );
          if (slowFrames.length > 32) slowFrames.removeLast();
        }
      }
    }

    binding.addTimingsCallback(collect);
    const formatted = bool.fromEnvironment('BLOAT_PROFILE_FORMATTED');
    final backend = PreviewBackend(
      roomCount: 1000,
      historySize: 100000,
      historyText: formatted ? _formattedText : null,
    );
    final started = DateTime.now().toUtc();
    final startup = Stopwatch()..start();
    await tester.pumpWidget(BloatApp(initialBackend: backend));
    while (find.byType(DesktopShell).evaluate().isEmpty) {
      await tester.pump();
    }
    final controller = tester
        .widget<DesktopShell>(find.byType(DesktopShell))
        .controller;
    final startupMs = startup.elapsedMicroseconds / 1000;
    await tester.pumpAndSettle();
    final switches = <double>[];
    final stages = <String, Object>{};

    Future<void> measure(String name, Future<void> Function() run) async {
      phase = name;
      final begin = DateTime.now().toUtc();
      final startMicros = developer.Timeline.now;
      try {
        await run();
        // Allow the engine's batched timing callback to report this phase.
        await tester.pump(const Duration(seconds: 1));
      } finally {
        intervals.add({
          'phase': name,
          'start': begin.toIso8601String(),
          'end': DateTime.now().toUtc().toIso8601String(),
          'start_micros': startMicros,
          'end_micros': developer.Timeline.now,
        });
      }
    }

    try {
      await measure('room_switch_and_history', () async {
        for (var i = 0; i < 30; i++) {
          final watch = Stopwatch()..start();
          await controller.selectRoom(controller.rooms.value[i % 10]);
          while (controller.timeline.value.loading) {
            await tester.pump();
          }
          await tester.pump();
          switches.add(watch.elapsedMicroseconds / 1000);
          await tester.pumpAndSettle();
        }
        for (var i = 0; i < 16; i++) {
          await controller.loadEarlier();
          await tester.pumpAndSettle();
        }
        expect(controller.timeline.value.messages.length, 500);
      });
      final input = find.byKey(const ValueKey('message-input'));
      final viewport = find.byKey(const ValueKey('timeline-viewport'));
      var sends = 0;
      await measure('typing_scrolling_fixture_send_burst', () async {
        final room = controller.selection.value!.id;
        final timer = Timer.periodic(const Duration(milliseconds: 10), (_) {
          unawaited(backend.sendText(room, 'Synthetic burst ${sends++}'));
        });
        try {
          final watch = Stopwatch()..start();
          while (watch.elapsed < const Duration(seconds: 30)) {
            await tester.enterText(
              input,
              'Typing during fixture updates ${watch.elapsedMilliseconds}',
            );
            await tester.timedDrag(
              viewport,
              const Offset(0, 160),
              const Duration(milliseconds: 250),
            );
            await tester.pump(const Duration(milliseconds: 100));
            await tester.timedDrag(
              viewport,
              const Offset(0, -160),
              const Duration(milliseconds: 250),
            );
          }
        } finally {
          timer.cancel();
        }
        expect(
          controller.timeline.value.messages.length,
          lessThanOrEqualTo(500),
        );
        stages['fixture_sends'] = sends;
      });
      await measure('switch_scroll_soak', () async {
        final watch = Stopwatch()..start();
        var room = 0;
        while (watch.elapsed.inSeconds < soakSeconds) {
          await controller.selectRoom(controller.rooms.value[room++ % 10]);
          await tester.pumpAndSettle();
          await controller.loadEarlier();
          await tester.drag(viewport, const Offset(0, 120));
          await tester.pump(const Duration(milliseconds: 500));
        }
      });
      await tester.enterText(input, '');
      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pumpAndSettle();
      await measure('idle', () async {
        // No repeated pumps: CPU samples should reflect a quiescent app.
        await Future<void>.delayed(Duration(seconds: idleSeconds));
      });
    } finally {
      binding.removeTimingsCallback(collect);
      binding.reportData = {
        'schema': 1,
        'mode': 'profile',
        'pid': pid,
        'display_refresh_hz': tester.view.display.refreshRate,
        'window_logical_width':
            tester.view.physicalSize.width / tester.view.devicePixelRatio,
        'window_logical_height':
            tester.view.physicalSize.height / tester.view.devicePixelRatio,
        'started': started.toIso8601String(),
        'finished': DateTime.now().toUtc().toIso8601String(),
        'workload':
            'Flutter PreviewBackend; 1000 rooms, 100000 generated history, '
            'max 500 displayed; no Matrix sync/decryption'
            '${formatted ? '; every other message formatted' : ''}',
        'soak_seconds': soakSeconds,
        'idle_seconds': idleSeconds,
        'startup_to_fixture_room_list_ms': startupMs,
        'room_switch_ms': _summary(switches),
        'frames': {
          for (final entry in phases.entries) entry.key: entry.value.report(),
        },
        'intervals': intervals,
        'slow_frames': slowFrames,
        ...stages,
      };
      await tester.pumpWidget(const SizedBox.shrink());
      await controller.dispose();
    }
  });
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

/// With BLOAT_PROFILE_FORMATTED, every other message carries Matrix HTML:
/// inline code, lists, a code block, links and emphasis, as in a technical
/// conversation.
({String body, String? formattedBody})? _formattedText(int index) {
  if (index.isEven) return null;
  final (body, html) = _formattedBodies[index ~/ 2 % _formattedBodies.length];
  return (body: body, formattedBody: html);
}

const _formattedBodies = [
  (
    'Run `flutter test` and `cargo clippy` before you push.',
    'Run <code>flutter test</code> and <code>cargo clippy</code> before you '
        'push.',
  ),
  (
    'Steps: 1. Pull master 2. Run tool/check.sh 3. Push',
    '<p>Steps:</p><ol><li>Pull <code>master</code></li><li>Run '
        '<code>tool/check.sh</code> and read the output</li><li>Push the '
        'branch</li></ol>',
  ),
  (
    'final items = await load();',
    '<pre><code class="language-dart">final items = await load();\n'
        'for (final item in items) {\n  print(item.name);\n}\n'
        '</code></pre>',
  ),
  (
    'Notes: timeline, threads, search',
    '<ul><li>Timeline uses <code>WindowedTimeline</code></li><li>Threads'
        '<ul><li>Overview refreshes after <code>1 s</code></li><li>Panes '
        'keep drafts</li></ul></li><li>Search is local</li></ul>',
  ),
  (
    'Bold, italic and a link to the docs.',
    '<strong>Bold</strong>, <em>italic</em> and a <a '
        'href="https://example.org/docs">link to the docs</a>.',
  ),
];
