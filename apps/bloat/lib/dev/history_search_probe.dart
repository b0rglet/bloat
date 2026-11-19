// Normal-binding rendering probe. Uses generated app models and no account.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' show FrameTiming;

import '../app/bloat_app.dart';
import '../app/desktop_shell.dart';
import '../app/native_widgets.dart';
import '../core/chat_backend.dart';
import '../core/chat_controller.dart';
import '../core/event_navigation_backend.dart';
import '../core/models.dart';
import '../core/preview_backend.dart';
import '../core/thread_backend.dart';
import '../features/search/cached_search_dialog.dart' show searchMatchExcerpt;
import '../features/timeline/conversation_view.dart';
import '../platform/desktop_services.dart';
import 'performance_histogram.dart';

class _HistoryBackend extends PreviewBackend
    implements
        ConcurrentTimelineBackend,
        ThreadBackend,
        EventNavigationBackend {
  _HistoryBackend() : super(roomCount: 1000, historySize: 100000);
  final _streams = <int, StreamController<TimelineBatch>>{};
  String event(String room, int index) => '\$history-${room.hashCode}-$index';
  ChatMessage message(
    String room,
    int index, {
    String? root,
    bool original = false,
  }) => ChatMessage(
    id: root != null && !original ? 'thread-$index' : 'history-$room-$index',
    eventId: original
        ? root
        : root != null
        ? '\$thread-$index'
        : event(room, index),
    threadRootId: original ? null : root,
    threadReplyCount: original ? 499 : 0,
    senderId: '@fixture:test',
    senderName: 'Fixture',
    body: List.filled(
      index % 47 == 0
          ? 35
          : index % 5 == 0
          ? 3
          : 1,
      'History message $index · punctuation and 🦀',
    ).join('\n'),
    timestamp: DateTime(2026).add(Duration(minutes: index)),
  );
  Stream<TimelineBatch> _open(String room, int sub, List<ChatMessage> items) {
    final channel = StreamController<TimelineBatch>();
    _streams[sub] = channel;
    scheduleMicrotask(
      () => channel.add(
        TimelineBatch(subscriptionId: sub, sequence: 0, messages: items),
      ),
    );
    return channel.stream;
  }

  @override
  Stream<TimelineBatch> watchTimeline(String room, int sub) =>
      _open(room, sub, List.generate(500, (i) => message(room, 99500 + i)));
  @override
  Stream<TimelineBatch> watchEvent(String room, int sub, String id) {
    final target = int.parse(id.split('-').last);
    final start = (target - 250).clamp(0, 99500);
    return _open(
      room,
      sub,
      List.generate(500, (i) => message(room, start + i)),
    );
  }

  @override
  Stream<TimelineBatch> watchThread(
    String room,
    int sub,
    String root, {
    String? eventId,
  }) => _open(room, sub, [
    message(room, 0, root: root, original: true),
    for (var i = 1; i < 500; i++) message(room, i, root: root),
  ]);
  @override
  Future<ChatBackend> createTimelineView() async => _HistoryBackend();
  @override
  Future<bool> loadEarlier(int sub) async => true;
  @override
  Future<bool> loadNewer(int sub) async => true;
  @override
  Future<void> closeTimeline(int sub) async {
    await _streams.remove(sub)?.close();
  }

  @override
  Future<void> sendThreadText(String room, String root, String body) async {}
  @override
  Future<void> markThreadRead(
    String room,
    String root,
    String event,
    bool public,
  ) async {}
  @override
  Future<MessageLocation> resolveMessageLink(String link) async =>
      throw const ChatFailure('No network in this rendering fixture.');
  @override
  Future<void> shutdown() async {
    for (final stream in _streams.values) {
      await stream.close();
    }
    _streams.clear();
    await super.shutdown();
  }
}

// Time one screen of snippets separately from room and thread frame timings.
Map<String, Object> _excerptTimings() {
  const query = 'search result';
  final results = <String, Object>{};
  for (final entry in {
    'ascii': 'A fairly short log line for this task.\n' * 1250 + query,
    'multilingual': 'Alpha, İ, ñ, 😀 and some text in a line.\n' * 1050 + query,
  }.entries) {
    final samples = <int>[];
    for (var round = 0; round <= 25; round++) {
      final timer = Stopwatch()..start();
      for (var row = 0; row < 8; row++) {
        if (!searchMatchExcerpt(entry.value, query).contains(query)) {
          throw StateError('A result excerpt lost its match.');
        }
      }
      timer.stop();
      if (round > 0) samples.add(timer.elapsedMicroseconds);
    }
    samples.sort();
    results[entry.key] = {
      'body_bytes': utf8.encode(entry.value).length,
      'samples': samples.length,
      'rows_per_sample': 8,
      'median_micros': samples[12],
      'p95_micros': samples[23],
    };
  }
  return results;
}

Future<void> main() async {
  final binding = WidgetsFlutterBinding.ensureInitialized();
  if (Platform.environment['BLOAT_HISTORY_PROBE'] != '1') {
    throw StateError('Use the isolated history/search profiler.');
  }
  final backend = _HistoryBackend();
  ChatController? owner;
  final builds = PerformanceHistogram(), rasters = PerformanceHistogram();
  final roomJumps = PerformanceHistogram(bucketMicros: 1000),
      threadJumps = PerformanceHistogram(bucketMicros: 1000);
  var cycles = 0, failures = 0;
  bool failed = false;
  Map<String, Object?> geometry = {};
  void timing(List<FrameTiming> frames) {
    for (final frame in frames) {
      builds.add(frame.buildDuration.inMicroseconds);
      rasters.add(frame.rasterDuration.inMicroseconds);
    }
  }

  Future<void> until(bool Function() ready) async {
    final deadline = DateTime.now().add(const Duration(seconds: 20));
    while (!ready()) {
      if (DateTime.now().isAfter(deadline)) {
        throw StateError('History rendering target not visible.');
      }
      binding.scheduleFrame();
      await binding.endOfFrame;
      await Future<void>.delayed(const Duration(milliseconds: 2));
    }
  }

  bool visible(ChatController controller, String id) {
    Rect? target, viewport;
    var painted = false;
    void read(Element e) {
      final box = e.renderObject;
      if (box is RenderBox && box.hasSize) {
        if (e.widget case final MessageRow row when row.message.eventId == id) {
          target = box.localToGlobal(Offset.zero) & box.size;
        }
        if (e.widget.key == const ValueKey('timeline-viewport')) {
          viewport = box.localToGlobal(Offset.zero) & box.size;
        }
      }
      if (e.widget.key == const ValueKey('timeline-content') &&
          e.widget is Opacity) {
        painted = (e.widget as Opacity).opacity == 1;
      }
      e.visitChildElements(read);
    }

    void find(Element e) {
      if (e.widget case final ConversationView view
          when view.controller == controller && view.visible) {
        read(e);
        return;
      }
      e.visitChildElements(find);
    }

    binding.rootElement?.visitChildElements(find);
    Map<String, double>? rect(Rect? value) => value == null
        ? null
        : {
            'top': value.top,
            'bottom': value.bottom,
            'left': value.left,
            'right': value.right,
          };
    geometry = {
      'painted': painted,
      'target': rect(target),
      'viewport': rect(viewport),
      'loading': controller.timeline.value.loading,
      'messages': controller.timeline.value.messages.length,
    };
    return painted &&
        target != null &&
        viewport != null &&
        target!.overlaps(viewport!) &&
        math.min(target!.bottom, viewport!.bottom) -
                math.max(target!.top, viewport!.top) >=
            20;
  }

  try {
    runApp(BloatApp(initialBackend: backend));
    void findOwner(Element e) {
      if (e.widget case final DesktopShell shell) owner = shell.controller;
      e.visitChildElements(findOwner);
    }

    await until(() {
      final root = binding.rootElement;
      if (root != null) findOwner(root);
      return owner?.rooms.value.length == 1000;
    });
    final rooms = owner!.rooms.value.take(3).toList();
    await owner!.selectRoom(rooms.first);
    await until(() => !owner!.timeline.value.loading);
    debugPrint('BLOAT_HISTORY_PREPARED ${jsonEncode({'pid': pid})}');
    final desktop = const DesktopServices();
    final focusDeadline = DateTime.now().add(const Duration(seconds: 20));
    while (!(await desktop.status()).focused) {
      if (DateTime.now().isAfter(focusDeadline)) {
        throw StateError('History profiler needs foreground focus.');
      }
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }
    await Future<void>.delayed(const Duration(seconds: 2));
    binding.addTimingsCallback(timing);
    final watch = Stopwatch()..start();
    final seconds =
        int.tryParse(Platform.environment['BLOAT_HISTORY_SECONDS'] ?? '') ?? 60;
    var wideCycles = 0;
    debugPrint(
      'BLOAT_HISTORY_START ${jsonEncode({'binding': 'WidgetsFlutterBinding', 'pid': pid, 'seconds': seconds, 'rooms': 1000, 'virtual_history': 100000, 'displayed_per_pane': 500})}',
    );
    while (watch.elapsed.inSeconds < seconds) {
      if (!(await desktop.status()).focused) {
        throw StateError('History profiler lost foreground focus.');
      }
      final room = rooms[cycles % rooms.length];
      await owner!.selectRoom(room);
      await owner!.openThread(room, backend.event(room.id, 99500));
      final pane = owner!.threadPanel.value!;
      await until(() => !pane.timeline.value.loading);
      final threadId = '\$thread-${[1, 247, 499][cycles % 3]}';
      final threadWatch = Stopwatch()..start();
      await pane.navigateToEvent(room, threadId);
      await until(() => visible(pane, threadId));
      threadJumps.add(threadWatch.elapsedMicroseconds);
      final target = backend.event(room.id, [0, 17000, 99999][cycles % 3]);
      final roomWatch = Stopwatch()..start();
      await owner!.navigateToCachedEvent(room, target, searchResult: true);
      await until(() => visible(owner!, target));
      roomJumps.add(roomWatch.elapsedMicroseconds);
      if (owner!.threadSidebarOpen.value) wideCycles++;
      await Future<void>.delayed(const Duration(milliseconds: 100));
      cycles++;
    }
    binding.removeTimingsCallback(timing);
    debugPrint(
      'BLOAT_HISTORY_END ${jsonEncode({'cycles': cycles, 'two_pane_cycles': wideCycles, 'failed_targets': failures, 'builds': builds.report(), 'rasters': rasters.report(), 'room_target_visible': roomJumps.report(), 'thread_target_visible': threadJumps.report(), 'search_excerpts': _excerptTimings()})}',
    );
  } catch (error) {
    failed = true;
    failures++;
    debugPrint(
      'BLOAT_HISTORY_FAILED ${jsonEncode({'category': error.runtimeType.toString(), 'detail': error is StateError ? error.message : null, 'cycles': cycles, 'room_targets': roomJumps.count, 'thread_targets': threadJumps.count, 'geometry': geometry})}',
    );
  } finally {
    binding.removeTimingsCallback(timing);
    runApp(const SizedBox.shrink());
    await owner?.dispose();
    await backend.shutdown();
  }
  exit(failed ? 1 : 0);
}
