// Release UI stress with normal scheduling, no account, server or test binding.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' show FrameTiming;

import '../app/native_widgets.dart';

import '../app/bloat_app.dart';
import '../app/desktop_shell.dart';
import '../core/chat_controller.dart';
import '../core/preview_backend.dart';
import '../features/composer/message_composer.dart';
import '../platform/desktop_services.dart';
import 'performance_histogram.dart';

Future<void> main() async {
  final startup = Stopwatch()..start();
  final binding = WidgetsFlutterBinding.ensureInitialized();
  if (Platform.environment['BLOAT_SCALE_PROBE'] != '1') {
    throw StateError('Use the isolated UI scale runner.');
  }
  final backend = PreviewBackend(roomCount: 1000, historySize: 100000);
  ChatController? controller;
  bool failed = false;
  var cycles = 0;
  final builds = PerformanceHistogram(),
      rasters = PerformanceHistogram(),
      switches = PerformanceHistogram(bucketMicros: 1000);
  void timing(List<FrameTiming> frames) {
    for (final frame in frames) {
      builds.add(frame.buildDuration.inMicroseconds);
      rasters.add(frame.rasterDuration.inMicroseconds);
    }
  }

  Future<void> until(bool Function() predicate) async {
    final end = DateTime.now().add(const Duration(seconds: 60));
    while (!predicate()) {
      if (DateTime.now().isAfter(end)) {
        throw StateError('UI scale fixture timed out.');
      }
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  void visit(Element element) {
    if (element.widget case final DesktopShell shell) {
      controller = shell.controller;
    }
    element.visitChildElements(visit);
  }

  try {
    runApp(BloatApp(initialBackend: backend));
    await until(() {
      final root = binding.rootElement;
      if (root != null) visit(root);
      return controller?.rooms.value.length == 1000;
    });
    await binding.endOfFrame;
    final startupMicros = startup.elapsedMicroseconds;
    final startupRss = ProcessInfo.currentRss;
    final rooms = controller!.rooms.value.take(10).toList();
    for (final room in rooms) {
      await controller!.selectRoom(room);
      await until(() => !controller!.timeline.value.loading);
      for (var i = 0; i < 16; i++) {
        await controller!.loadEarlier();
        await binding.endOfFrame;
      }
      if (controller!.timeline.value.messages.length != 500) {
        throw StateError('Deep UI fixture was not loaded.');
      }
    }
    debugPrint(
      'BLOAT_SCALE_PREPARED ${jsonEncode({'pid': pid, 'startup_to_room_list_micros': startupMicros, 'startup_rss_bytes': startupRss})}',
    );
    final focusDeadline = DateTime.now().add(const Duration(seconds: 20));
    while (!(await const DesktopServices().status()).focused) {
      if (DateTime.now().isAfter(focusDeadline)) {
        throw StateError('UI scale fixture needs foreground focus.');
      }
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }
    FocusManager.instance.primaryFocus?.unfocus();
    await Future<void>.delayed(const Duration(seconds: 3));
    binding.addTimingsCallback(timing);
    final watch = Stopwatch()..start();
    final seconds =
        int.tryParse(Platform.environment['BLOAT_SCALE_SECONDS'] ?? '') ?? 60;
    debugPrint(
      'BLOAT_SCALE_START ${jsonEncode({'pid': pid, 'start': DateTime.now().toUtc().toIso8601String(), 'binding': 'WidgetsFlutterBinding', 'rooms': 1000, 'virtual_history': 100000, 'displayed_messages_per_room': 500, 'seconds': seconds})}',
    );
    while (watch.elapsed.inSeconds < seconds) {
      if (!(await const DesktopServices().status()).focused) {
        throw StateError('UI scale fixture lost foreground focus.');
      }
      final changed = Stopwatch()..start();
      await controller!.selectRoom(rooms[cycles % rooms.length]);
      await until(() => !controller!.timeline.value.loading);
      await binding.endOfFrame;
      switches.add(changed.elapsedMicroseconds);
      ScrollableState? viewport;
      EditableText? editor;
      void inspect(Element element, [bool composer = false]) {
        composer = composer || element.widget is MessageComposer;
        if (element is StatefulElement &&
            element.state is ScrollableState &&
            (element.state as ScrollableState).position.axisDirection ==
                AxisDirection.up) {
          viewport = element.state as ScrollableState;
          return;
        }
        if (composer && element.widget is EditableText) {
          editor = element.widget as EditableText;
          return;
        }
        element.visitChildElements((child) => inspect(child, composer));
      }

      inspect(binding.rootElement!);
      if (viewport == null || editor == null) {
        throw StateError('UI scale input targets are unavailable.');
      }
      viewport!.position.jumpTo(viewport!.position.maxScrollExtent * .6);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      viewport!.position.jumpTo(0);
      editor!.controller.text = 'Scale fixture draft $cycles';
      await Future<void>.delayed(const Duration(milliseconds: 300));
      editor!.controller.clear();
      cycles++;
    }
    binding.removeTimingsCallback(timing);
    debugPrint(
      'BLOAT_SCALE_END ${jsonEncode({'pid': pid, 'end': DateTime.now().toUtc().toIso8601String(), 'cycles': cycles, 'builds': builds.report(), 'rasters': rasters.report(), 'switch_to_frame': switches.report(), 'rss_bytes': ProcessInfo.currentRss, 'max_rss_bytes': ProcessInfo.maxRss})}',
    );
  } catch (error) {
    failed = true;
    debugPrint('BLOAT_SCALE_FAILED ${error.runtimeType}');
  } finally {
    binding.removeTimingsCallback(timing);
    runApp(const SizedBox.shrink());
    await controller?.dispose();
    await backend.shutdown();
  }
  exit(failed ? 1 : 0);
}
