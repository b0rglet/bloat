// Owned loopback workload for normal-binding release profiling, not app startup.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../app/native_widgets.dart';
import '../core/chat_controller.dart';
import '../core/maintenance_backend.dart';
import '../core/models.dart';
import '../core/native_backend.dart';
import 'performance_histogram.dart';

class GrowthFailure extends StateError {
  GrowthFailure(this.code, [this.details = const {}]) : super(code);
  final String code;
  // Fixed booleans/indices only: never messages, identifiers or SDK errors.
  final Map<String, Object?> details;
}

class _ArrivalSample {
  _ArrivalSample(this.first);
  final int first;
  int? decrypted, painted;
  bool missingKeys = false;
}

// Observe while the peer request is in flight. Waiting for the host's Sent
// polling loop before observing would add its polling interval to our timings.
class _ArrivalTrace {
  _ArrivalTrace(this.owner) {
    existing = owner.timeline.value.messages.map((m) => m.eventId).toSet();
    owner.timeline.addListener(_timeline);
    owner.visibility.addListener(_visibility);
  }
  final ChatController owner;
  final watch = Stopwatch()..start();
  late final Set<String?> existing;
  final samples = <String, _ArrivalSample>{};
  bool overflowed = false;

  void _timeline() {
    final now = watch.elapsedMicroseconds;
    for (final message in owner.timeline.value.messages) {
      final id = message.eventId;
      if (id == null || existing.contains(id)) continue;
      if (!samples.containsKey(id) && samples.length >= 600) {
        overflowed = true;
        continue;
      }
      final sample = samples.putIfAbsent(id, () => _ArrivalSample(now));
      if (message.kind == MessageKind.missingKeys) sample.missingKeys = true;
      if (message.kind == MessageKind.text) sample.decrypted ??= now;
    }
  }

  void _visibility() {
    final visible = owner.visibility.value;
    if (visible.generation != owner.timelineGeneration) return;
    // ConversationView publishes this after the frame's layout and paint.
    for (final message in visible.messages) {
      final sample = samples[message.eventId];
      if (sample?.decrypted != null) {
        sample!.painted ??= watch.elapsedMicroseconds;
      }
    }
  }

  void dispose() {
    owner.timeline.removeListener(_timeline);
    owner.visibility.removeListener(_visibility);
  }
}

class GrowthWorkload {
  GrowthWorkload({
    required this.binding,
    required this.controller,
    required this.backend,
    required this.server,
    required this.secret,
    required this.targets,
    required this.bodies,
    required this.phase,
    this.outageInterval = 300,
  });
  final WidgetsBinding binding;
  final ChatController controller;
  final NativeBackend backend;
  final Uri server;
  final String secret;
  final Map<String, String> targets, bodies;
  final void Function(String) phase;
  final int outageInterval;
  final _http = HttpClient();
  final _arrivals = PerformanceHistogram(bucketMicros: 1000);
  final _decrypted = PerformanceHistogram(bucketMicros: 1000);
  final _painted = PerformanceHistogram(bucketMicros: 1000);
  final _snapshotToDecrypted = PerformanceHistogram(bucketMicros: 1000);
  final _decryptedToPaint = PerformanceHistogram(bucketMicros: 1000);
  final _returnLive = PerformanceHistogram(bucketMicros: 1000);
  final _searchTimes = PerformanceHistogram(bucketMicros: 1000);
  var texts = 0, replies = 0, searches = 0, outages = 0, missingKeys = 0;
  var _nextOutage = 0;
  var stage = 'ready';

  Map<String, Object> report() => {
    'timing_origin':
        'before loopback peer-send request; observers attached before request',
    'paint_observation': 'ConversationView post-frame visibility',
    'search_timing_scope': 'Includes the controlled concurrent peer send before context navigation',
    'texts_painted': texts,
    'thread_replies_painted': replies,
    'exact_search_targets_painted': searches,
    'outage_queue_roundtrips': outages,
    'initially_missing_keys': missingKeys,
    'peer_request_to_sdk_observed': _arrivals.report(),
    'peer_request_to_decrypted_observed': _decrypted.report(),
    'peer_request_to_painted_observed': _painted.report(),
    'sdk_observed_to_decrypted': _snapshotToDecrypted.report(),
    'decrypted_observed_to_painted': _decryptedToPaint.report(),
    'return_live_to_painted': _returnLive.report(),
    'concurrent_search_workflow_to_frame': _searchTimes.report(),
    'stage': stage,
  };

  Future<Map<String, dynamic>> control(Map<String, Object> value) async {
    final request = await _http.postUrl(server.resolve('/__bloat_test__/room'));
    request.headers.set('X-Bloat-Test-Control', secret);
    request.headers.contentType = ContentType.json;
    final bytes = utf8.encode(jsonEncode(value));
    request.contentLength = bytes.length;
    request.add(bytes);
    final response = await request.close().timeout(
      const Duration(seconds: 120),
    );
    if (response.statusCode != 200) {
      throw GrowthFailure('fixture_control', {'status': response.statusCode});
    }
    return jsonDecode(await response.transform(utf8.decoder).join())
        as Map<String, dynamic>;
  }

  Future<void> changed(
    Listenable source,
    bool Function() ready, {
    int seconds = 30,
  }) async {
    final done = Completer<void>();
    void check() {
      if (!done.isCompleted && ready()) done.complete();
    }

    source.addListener(check);
    try {
      check();
      await done.future.timeout(Duration(seconds: seconds));
    } finally {
      source.removeListener(check);
    }
  }

  Future<void> _paint(
    ChatController owner,
    String event,
    String body,
    Stopwatch watch, {
    bool measureArrival = true,
    _ArrivalTrace? trace,
  }) async {
    stage = 'arrival_snapshot';
    await changed(
      owner.timeline,
      () => owner.timeline.value.messages.any((m) => m.eventId == event),
    );
    stage = 'arrival_decryption';
    await changed(
      owner.timeline,
      () => owner.timeline.value.messages.any(
        (m) =>
            m.eventId == event && m.kind == MessageKind.text && m.body == body,
      ),
    );
    stage = 'arrival_paint';
    await changed(
      owner.visibility,
      () =>
          owner.visibility.value.generation == owner.timelineGeneration &&
          owner.visibility.value.messages.any((m) => m.eventId == event),
    );
    await binding.endOfFrame.timeout(const Duration(seconds: 3));
    if (measureArrival) {
      final sample = trace?.samples[event];
      if (trace == null ||
          trace.overflowed ||
          sample?.decrypted == null ||
          sample?.painted == null) {
        throw GrowthFailure('arrival_trace_missing');
      }
      _arrivals.add(sample!.first);
      _decrypted.add(sample.decrypted!);
      _painted.add(sample.painted!);
      _snapshotToDecrypted.add(sample.decrypted! - sample.first);
      _decryptedToPaint.add(sample.painted! - sample.decrypted!);
      if (sample.missingKeys) missingKeys++;
    } else {
      _returnLive.add(watch.elapsedMicroseconds);
    }
  }

  Future<void> room(ChatRoom room) async {
    phase('live_arrival');
    stage = 'peer_send';
    final trace = _ArrivalTrace(controller);
    try {
      final sent = await control({'kind': 'peer_text', 'room': room.id});
      await _paint(
        controller,
        sent['event'] as String,
        sent['body'] as String,
        trace.watch,
        trace: trace,
      );
      texts++;
    } finally {
      trace.dispose();
    }
  }

  Future<void> cycle(int index, int elapsed) async {
    final room = controller.selection.value!;
    phase('live_search');
    stage = 'search';
    CachedSearchSnapshot? result;
    Object? searchError;
    final updated = ValueNotifier(0);
    final reveal = controller.obscureConversation();
    final exposed = <String>{};
    void observeExposure() {
      if (controller.conversationObscured.value ||
          controller.visibility.value.generation !=
              controller.timelineGeneration) {
        return;
      }
      for (final row in controller.visibility.value.messages) {
        if (exposed.length < 1000) exposed.add(row.eventId);
      }
    }

    controller.visibility.addListener(observeExposure);
    controller.conversationObscured.addListener(observeExposure);
    final watch = Stopwatch()..start();
    final subscription = backend
        .searchCachedMessages(bodies[room.id]!, roomId: room.id)
        .listen(
          (value) {
            result = value;
            updated.value++;
          },
          onError: (Object error) {
            searchError = error;
            updated.value++;
          },
        );
    try {
      // Keep the search stream live while a new encrypted event arrives.
      final sent = await control({'kind': 'peer_text', 'room': room.id});
      await changed(
        updated,
        () => result?.complete == true || searchError != null,
      );
      if (searchError != null ||
          !result!.results.any((m) => m.eventId == targets[room.id])) {
        stage = searchError != null ? 'search_error' : 'search_target_missing';
        throw GrowthFailure('cached_search_target', {
          'source_error': searchError != null,
        });
      }
      stage = 'search_context';
      await controller.navigateToEvent(room, targets[room.id]!);
      await changed(
        controller.timeline,
        () =>
            !controller.timeline.value.loading &&
            controller.timeline.value.messages.any(
              (m) => m.eventId == targets[room.id] && m.body == bodies[room.id],
            ),
      );
      reveal();
      await changed(
        controller.visibility,
        () =>
            controller.visibility.value.generation ==
                controller.timelineGeneration &&
            controller.visibility.value.messages.any(
              (m) => m.eventId == targets[room.id],
            ),
      );
      await binding.endOfFrame.timeout(const Duration(seconds: 3));
      _searchTimes.add(watch.elapsedMicroseconds);
      searches++;
      await Future<void>.delayed(const Duration(milliseconds: 400));
      final marker = await control({'kind': 'read_marker', 'room': room.id});
      if (marker['event'] == sent['event']) {
        final event = sent['event'] as String;
        final state = controller.timeline.value;
        final progress = controller.reads.forRoom(room.id);
        throw GrowthFailure('historical_search_read_marker', {
          'incoming_exposed': exposed.contains(event),
          'incoming_locally_viewed': controller.reads.locallyViewed(
            room.id,
            event,
          ),
          'local_full_matches_incoming': progress?.fullyRead == event,
          'local_seen_matches_incoming': progress?.seen == event,
          'incoming_index': state.messages.indexWhere(
            (m) => m.eventId == event,
          ),
          'target_index': state.messages.indexWhere(
            (m) => m.eventId == targets[room.id],
          ),
          'context_is_historical': state.isHistorical,
          'context_length': state.messages.length,
          'exposure_count': exposed.length,
        });
      }
      stage = 'search_return_live';
      final returnWatch = Stopwatch()..start();
      await controller.returnToLive();
      await _paint(
        controller,
        sent['event'] as String,
        sent['body'] as String,
        returnWatch,
        measureArrival: false,
      );
      texts++;
    } finally {
      controller.visibility.removeListener(observeExposure);
      controller.conversationObscured.removeListener(observeExposure);
      reveal();
      final previousStage = stage;
      stage = 'search_cancel';
      await subscription.cancel().timeout(const Duration(seconds: 10));
      stage = previousStage;
      updated.dispose();
    }
    if (index % 5 == 0) {
      phase('thread_arrival');
      stage = 'thread_open';
      await controller.openThread(room, targets[room.id]!);
      final thread = controller.threadPanel.value;
      if (thread == null) {
        throw GrowthFailure('thread_panel_not_open');
      }
      final trace = _ArrivalTrace(thread);
      try {
        final sent = await control({'kind': 'peer_thread', 'room': room.id});
        await _paint(
          thread,
          sent['event'] as String,
          sent['body'] as String,
          trace.watch,
          trace: trace,
        );
        if (controller.timeline.value.messages.any(
          (m) => m.eventId == sent['event'],
        )) {
          throw GrowthFailure('thread_reply_in_main');
        }
      } finally {
        trace.dispose();
      }
      await Future<void>.delayed(const Duration(milliseconds: 400));
      replies++;
      await controller.closeThread();
    }
    if (_nextOutage == 0) _nextOutage = outageInterval;
    if (elapsed >= _nextOutage) {
      _nextOutage = elapsed + outageInterval;
      phase('offline_queue');
      stage = 'network_offline';
      await control({'kind': 'network', 'online': false});
      try {
        await changed(
          controller.connection,
          () => controller.connection.value == ConnectionStatus.reconnecting,
          seconds: 90,
        );
        stage = 'offline_cached_search';
        final cached = await backend
            .searchCachedMessages(bodies[room.id]!, roomId: room.id)
            .firstWhere((value) => value.complete)
            .timeout(const Duration(seconds: 30));
        if (!cached.results.any((m) => m.eventId == targets[room.id])) {
          throw GrowthFailure('offline_search_target');
        }
        final text = 'Growth queued text $outages',
            name = 'Growth queued file $outages.bin';
        await controller.sendText(room.id, text);
        await backend.sendAttachment(
          room.id,
          name,
          'application/octet-stream',
          Uint8List.fromList(List.generate(262144, (i) => i % 251)),
        );
        await controller.flushLocalState();
        await control({'kind': 'network', 'online': true});
        stage = 'queue_recovery';
        await changed(
          controller.connection,
          () => controller.connection.value == ConnectionStatus.online,
          seconds: 90,
        );
        final barrier = '$text audit barrier';
        await controller.sendText(room.id, barrier);
        await changed(
          controller.timeline,
          () => controller.timeline.value.messages.any(
            (m) =>
                m.isOwn &&
                m.body == barrier &&
                m.eventId != null &&
                m.status == SendStatus.sent,
          ),
          seconds: 90,
        );
        final audit = await control({
          'kind': 'audit_queue',
          'room': room.id,
          'text': text,
          'name': name,
        });
        if (audit['exactly_once'] != true ||
            audit['encrypted_bytes_equal'] != true) {
          throw GrowthFailure('outage_queue_audit');
        }
        outages++;
      } finally {
        await control({'kind': 'network', 'online': true});
      }
    }
    stage = 'ready';
  }

  void dispose() => _http.close(force: true);
}
