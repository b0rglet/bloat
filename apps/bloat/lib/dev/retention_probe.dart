import 'fixture_credentials.dart';

// Local performance entry point: normal Flutter binding, real encrypted SDK.
import 'dart:async';
import 'dart:convert';
import 'dart:developer' as developer;
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' show FramePhase, FrameTiming, PlatformDispatcher;

import '../app/native_widgets.dart';

import 'package:flutter/foundation.dart' show kReleaseMode, FlutterError;
import 'package:path_provider/path_provider.dart';

import '../app/bloat_app.dart';
import 'performance_histogram.dart';
import 'growth_workload.dart';
import '../app/desktop_shell.dart';
import '../core/chat_controller.dart';
import '../core/native_backend.dart';
import '../core/models.dart';
import '../core/thread_backend.dart';
import '../features/composer/message_composer.dart';
import '../features/media/attachment_view.dart';
import '../features/media/media_history_view.dart';
import '../platform/desktop_services.dart';
import '../platform/session_vault.dart';

class _IdleDesktop extends DesktopServices {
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

// Only fixed fixture codes are logged. SDK failures can contain private data.
class _ProbeFailure extends StateError {
  _ProbeFailure(this.code) : super(code);
  final String code;
}

Future<void> main() async {
  final binding = WidgetsFlutterBinding.ensureInitialized();
  final config = await fixtureEnvironment();
  final server = config['BLOAT_TEST_SERVER'] ?? '';
  if (config['BLOAT_RETENTION_PROBE'] != '1' ||
      !server.startsWith('http://127.0.0.1:')) {
    throw StateError(
      'Run tool/profile_matrix_retention.sh with isolated local accounts.',
    );
  }
  final run = config['BLOAT_TEST_RUN']!;
  final root =
      '${(await getApplicationSupportDirectory()).path}/retention-probe/$run';
  final vault = SessionVault(namespace: 'bloat.retention.$run');
  NativeBackend? backend;
  ChatController? controller;
  var failed = false;
  GrowthWorkload? growth;
  Timer? progressTimer;
  var frameworkErrors = 0, unhandledErrors = 0;
  final previousFrameworkHandler = FlutterError.onError;
  final previousAsyncHandler = PlatformDispatcher.instance.onError;
  FlutterError.onError = (details) {
    frameworkErrors++;
    debugPrint(
      'BLOAT_RETENTION_FRAMEWORK_ERROR ${jsonEncode({'type': details.exception.runtimeType.toString(), 'library': details.library})}',
    );
  };
  PlatformDispatcher.instance.onError = (error, stack) {
    unhandledErrors++;
    debugPrint(
      'BLOAT_RETENTION_ASYNC_ERROR ${jsonEncode({'type': error.runtimeType.toString()})}',
    );
    return true;
  };
  final phaseFrames = <String, (PerformanceHistogram, PerformanceHistogram)>{};
  Map<String, Object> phaseFrameReport() => {
    for (final entry in phaseFrames.entries)
      entry.key: {
        'builds': entry.value.$1.report(),
        'rasters': entry.value.$2.report(),
      },
  };
  final builds = PerformanceHistogram(),
      rasters = PerformanceHistogram(),
      cachedSwitches = PerformanceHistogram(bucketMicros: 1000),
      firstBatches = PerformanceHistogram(bucketMicros: 1000),
      firstVisible = PerformanceHistogram(bucketMicros: 1000),
      decryptedVisible = PerformanceHistogram(bucketMicros: 1000);
  var firstBatchesWithMissingKeys = 0;
  var cycles = 0, switches = 0, maxSwitchMicros = 0;
  var scrollActions = 0, composerEdits = 0;
  var mediaVisits = 0, mediaPageLoads = 0, decodedImages = 0;
  var maxMediaPage = 0;
  var disposedMediaChecks = 0, maxImageCacheBytes = 0;
  final phases = <(int, String)>[];
  final lateBuilds = <Map<String, Object>>[];
  final lateFrames = <Map<String, Object>>[];
  final nativeFocusEvents = <Map<String, Object>>[];
  StreamSubscription<DesktopEvent>? nativeFocusObserver;
  var measuring = false, nativeFocused = false, strictFocusLost = false;
  var nativeFocusLosses = 0;
  var frameSequence = 0;
  final focusRecoveries = <Map<String, Object>>[];
  void phase(String name) {
    phases.add((developer.Timeline.now, name));
    if (phases.length > 128) phases.removeAt(0);
  }

  void timing(List<FrameTiming> values) {
    for (final frame in values) {
      builds.add(frame.buildDuration.inMicroseconds);
      rasters.add(frame.rasterDuration.inMicroseconds);
      frameSequence++;
      final buildStart = frame.timestampInMicroseconds(FramePhase.buildStart);
      final buildPhase =
          phases.where((p) => p.$1 <= buildStart).lastOrNull?.$2 ?? 'unknown';
      final phaseStats = phaseFrames.putIfAbsent(
        buildPhase,
        () => (PerformanceHistogram(), PerformanceHistogram()),
      );
      phaseStats.$1.add(frame.buildDuration.inMicroseconds);
      phaseStats.$2.add(frame.rasterDuration.inMicroseconds);
      if (frame.buildDuration.inMicroseconds > 16667 ||
          frame.rasterDuration.inMicroseconds > 16667) {
        final rasterStart = frame.timestampInMicroseconds(
          FramePhase.rasterStart,
        );
        final rasterFinish = frame.timestampInMicroseconds(
          FramePhase.rasterFinish,
        );
        final entry = <String, Object>{
          'sequence': frameSequence,
          'build_start_us': buildStart,
          'build_finish_us': frame.timestampInMicroseconds(
            FramePhase.buildFinish,
          ),
          'raster_start_us': rasterStart,
          'raster_finish_us': rasterFinish,
          'build_us': frame.buildDuration.inMicroseconds,
          'raster_us': frame.rasterDuration.inMicroseconds,
          'focused_at_timing_delivery': nativeFocused,
          'recent_delivered_focus_events': nativeFocusEvents.reversed
              .take(8)
              .toList(),
          'build_phase': buildPhase,
          'raster_phase':
              phases.where((p) => p.$1 <= rasterStart).lastOrNull?.$2 ??
              'unknown',
          'overlaps_focus_recovery': phases.any(
            (p) =>
                p.$2 == 'focus_recovery' &&
                p.$1 >= buildStart &&
                p.$1 <= rasterFinish,
          ),
        };
        lateFrames.add(entry);
        if (lateFrames.length > 64) {
          lateFrames.removeAt(0);
        }
        if (config['BLOAT_RETENTION_TRACE_FRAMES'] == '1' &&
            (frame.buildDuration.inMicroseconds > 33333 ||
                frame.rasterDuration.inMicroseconds > 33333)) {
          debugPrint('BLOAT_RETENTION_LATE_FRAME ${jsonEncode(entry)}');
        }
      }
      if (frame.buildDuration.inMicroseconds > 16667 &&
          lateBuilds.length < 32) {
        final start = frame.timestampInMicroseconds(FramePhase.buildStart);
        lateBuilds.add({
          'build_start_us': start,
          'build_us': frame.buildDuration.inMicroseconds,
          'phase':
              phases.where((p) => p.$1 <= start).lastOrNull?.$2 ?? 'unknown',
        });
      }
    }
  }

  Future<void> until(bool Function() predicate) async {
    final end = DateTime.now().add(const Duration(seconds: 90));
    while (!predicate()) {
      if (DateTime.now().isAfter(end)) {
        throw StateError('Retention probe did not reach encrypted chat.');
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  }

  Future<void> changedUntil(
    Listenable source,
    bool Function() predicate,
  ) async {
    final done = Completer<void>();
    void check() {
      if (!done.isCompleted && predicate()) done.complete();
    }

    source.addListener(check);
    try {
      check();
      await done.future.timeout(const Duration(seconds: 90));
    } finally {
      source.removeListener(check);
    }
  }

  try {
    // Observe real focus independently from the fixture's injected read-state
    // adapter. Delivery timestamps are not OS event-occurrence timestamps.
    nativeFocusObserver = const DesktopServices().events.listen((event) {
      if (event is! DesktopFocusChanged) return;
      final focused = event.focused;
      if (focused == nativeFocused) return;
      nativeFocused = focused;
      if (!measuring) return;
      final observation = <String, Object>{
        'delivered_timeline_us': developer.Timeline.now,
        'focused': focused,
      };
      nativeFocusEvents.add(observation);
      if (nativeFocusEvents.length > 64) {
        nativeFocusEvents.removeAt(0);
      }
      if (!focused) {
        nativeFocusLosses++;
        if (config['BLOAT_RETENTION_REQUIRE_FOREGROUND'] == '1') {
          strictFocusLost = true;
        }
      }
      if (config['BLOAT_RETENTION_TRACE_FRAMES'] == '1') {
        debugPrint('BLOAT_RETENTION_NATIVE_FOCUS ${jsonEncode(observation)}');
      }
    });
    backend = await NativeBackend.login(
      homeserver: server,
      username: 'alice',
      password: config['BLOAT_TEST_PASSWORD']!,
      vault: vault,
      storageRoot: root,
    );
    runApp(BloatApp(initialBackend: backend, desktopServices: _IdleDesktop()));
    void visit(Element element) {
      if (element.widget case final DesktopShell shell) {
        controller = shell.controller;
      }
      element.visitChildElements(visit);
    }

    await until(() {
      final rootElement = binding.rootElement;
      if (rootElement != null) visit(rootElement);
      return controller != null &&
          controller!.rooms.value.length >=
              (int.tryParse(config['BLOAT_RETENTION_ROOM_COUNT'] ?? '') ?? 3);
    });
    await backend.recoverKeys(config['BLOAT_TEST_ALICE_RECOVERY']!);
    await controller!.selectRoom(
      controller!.rooms.value.firstWhere(
        (r) => r.id == config['BLOAT_TEST_ROOM'],
      ),
    );
    await until(
      () => controller!.timeline.value.messages.any(
        (m) =>
            m.body.startsWith('Local encrypted') ||
            m.body.startsWith('Navigation fixture'),
      ),
    );
    debugPrint('BLOAT_RETENTION_PREPARED ${jsonEncode({'pid': pid})}');
    await const DesktopServices().invoke<void>('showWindow');
    FocusManager.instance.primaryFocus?.unfocus();
    await Future<void>.delayed(const Duration(seconds: 30));
    final native = await const DesktopServices().status();
    if (!native.focused) {
      throw StateError(
        'Retention probe requires the measured window in the foreground.',
      );
    }
    final roomIds = (jsonDecode(config['BLOAT_RETENTION_ROOMS']!) as List)
        .cast<String>();
    final targets = (jsonDecode(config['BLOAT_RETENTION_TARGETS']!) as Map)
        .cast<String, String>();
    if (config['BLOAT_RETENTION_GROWING'] == '1') {
      growth = GrowthWorkload(
        binding: binding,
        controller: controller!,
        backend: backend,
        server: Uri.parse(server),
        secret: config['BLOAT_TEST_CONTROL']!,
        targets: targets,
        bodies: (jsonDecode(config['BLOAT_RETENTION_TARGET_BODIES']!) as Map)
            .cast<String, String>(),
        phase: phase,
        outageInterval:
            int.tryParse(config['BLOAT_RETENTION_OUTAGE_INTERVAL'] ?? '') ??
            300,
      );
    }
    Future<void> openRoom(String id) async {
      phase('room_open');
      final watch = Stopwatch()..start();
      var batchRecorded = false;
      void recordBatch() {
        final state = controller!.timeline.value;
        if (!batchRecorded &&
            state.room?.id == id &&
            !state.loading &&
            state.messages.isNotEmpty) {
          batchRecorded = true;
          firstBatches.add(watch.elapsedMicroseconds);
          if (state.messages.any((m) => m.kind == MessageKind.missingKeys)) {
            firstBatchesWithMissingKeys++;
          }
        }
      }

      controller!.timeline.addListener(recordBatch);
      await controller!.selectRoom(
        controller!.rooms.value.firstWhere((r) => r.id == id),
      );
      await changedUntil(
        controller!.timeline,
        () =>
            !controller!.timeline.value.loading &&
            controller!.timeline.value.messages.isNotEmpty,
      );
      recordBatch();
      controller!.timeline.removeListener(recordBatch);
      await binding.endOfFrame.timeout(const Duration(seconds: 3));
      cachedSwitches.add(watch.elapsedMicroseconds);
      await changedUntil(
        controller!.visibility,
        () =>
            controller!.visibility.value.roomId == id &&
            controller!.visibility.value.generation ==
                controller!.timelineGeneration &&
            controller!.visibility.value.messages.isNotEmpty,
      );
      await binding.endOfFrame.timeout(const Duration(seconds: 3));
      firstVisible.add(watch.elapsedMicroseconds);
      await changedUntil(
        Listenable.merge([controller!.timeline, controller!.visibility]),
        () {
          final text = {
            for (final message in controller!.timeline.value.messages)
              if (message.kind == MessageKind.text)
                message.eventId: Object.hash(message.body, message.kind),
          };
          return controller!.visibility.value.messages.any(
            (slice) => text[slice.eventId] == slice.content,
          );
        },
      );
      decryptedVisible.add(watch.elapsedMicroseconds);
      phase('history_load');
      while (controller!.timeline.value.canLoadEarlier &&
          controller!.timeline.value.messages.length <
              (int.tryParse(config['BLOAT_RETENTION_LOADED_MESSAGES'] ?? '') ??
                  180)) {
        await controller!.loadEarlier();
        await Future<void>.delayed(const Duration(milliseconds: 80));
      }
      switches++;
      if (watch.elapsedMicroseconds > maxSwitchMicros) {
        maxSwitchMicros = watch.elapsedMicroseconds;
      }
    }

    Future<void> browseMedia() async {
      if (config['BLOAT_RETENTION_MEDIA'] != '1') return;
      final imageCache = PaintingBinding.instance.imageCache;
      phase('media_history');
      controller!.showInspector(ConversationInspectorPage.media);
      MediaHistoryView? gallery;
      Element? galleryElement;
      void locate(Element element) {
        if (element.widget case final MediaHistoryView view) {
          gallery = view;
          galleryElement = element;
        }
        element.visitChildElements(locate);
      }

      await until(() {
        locate(binding.rootElement!);
        return gallery?.history?.page != null && !gallery!.history!.loading;
      });
      final history = gallery!.history!;
      // Arrivals move the seeded images farther back throughout a growing run.
      // Keep the scan bounded, but cover the deep-history fixture as well as
      // the initial 620-message dataset. Every page still comes from the SDK.
      for (var attempt = 0; attempt < 100; attempt++) {
        if (history.page!.items.any((m) => m.attachment?.image == true)) break;
        if (history.loading) {
          await until(() => !history.loading);
        } else if (history.page!.missingKeys > 0) {
          await Future<void>.delayed(const Duration(milliseconds: 500));
          await history.refresh();
        } else if (history.canLoadOlder) {
          await history.older();
        } else {
          break;
        }
        mediaPageLoads++;
        maxMediaPage = math.max(maxMediaPage, history.pageNumber);
      }
      if (!history.page!.items.any((m) => m.attachment?.image == true)) {
        throw _ProbeFailure('historical_images_not_found');
      }
      await binding.endOfFrame;
      ScrollableState? scroll;
      void enable(Element element) {
        if (element.widget case final CupertinoSwitch toggle) {
          toggle.onChanged?.call(true);
        }
        element.visitChildElements(enable);
      }

      enable(galleryElement!);
      final decoded = <String>{};
      void inspect(Element element, [String? attachment]) {
        if (element.widget case final AttachmentView view) {
          attachment = view.attachment.name;
        }
        if (element.widget case RawImage(image: final image?)) {
          if (attachment != null) decoded.add(attachment);
          // Access the decoded image so a placeholder cannot satisfy the probe.
          if (image.width == 0) throw _ProbeFailure('empty_preview_image');
        }
        if (element is StatefulElement && element.state is ScrollableState) {
          final state = element.state as ScrollableState;
          if (state.position.axisDirection == AxisDirection.down) {
            scroll = state;
          }
        }
        element.visitChildElements((child) => inspect(child, attachment));
      }

      phase('media_preview');
      for (var step = 0; step < 8; step++) {
        await Future<void>.delayed(const Duration(milliseconds: 350));
        inspect(galleryElement!);
        maxImageCacheBytes = math.max(
          maxImageCacheBytes,
          imageCache.currentSizeBytes,
        );
        final position = scroll?.position;
        if (position != null && position.hasContentDimensions) {
          position.jumpTo(position.maxScrollExtent * (step % 4) / 3);
        }
      }
      if (decoded.isEmpty) {
        throw _ProbeFailure('preview_not_decoded');
      }
      decodedImages += decoded.length;
      mediaVisits++;
      controller!.showInspector(ConversationInspectorPage.details);
      await binding.endOfFrame;
      await until(
        () =>
            imageCache.currentSizeBytes == 0 &&
            imageCache.liveImageCount == 0 &&
            imageCache.pendingImageCount == 0,
      );
      disposedMediaChecks++;
      await controller!.closeThread();
    }

    // Exercise every room/context before measurement so retained caches and
    // shaders have a fixed, representative working set.
    for (final id in roomIds) {
      await openRoom(id);
      await controller!.navigateToEvent(
        controller!.selection.value!,
        targets[id]!,
      );
      await until(
        () =>
            !controller!.timeline.value.loading &&
            controller!.timeline.value.messages.any(
              (m) => m.eventId == targets[id],
            ),
      );
      await controller!.returnToLive();
      await until(() => !controller!.timeline.value.loading);
      await browseMedia();
    }
    await Future<void>.delayed(const Duration(seconds: 10));
    switches = 0;
    maxSwitchMicros = 0;
    cachedSwitches.reset();
    firstBatches.reset();
    firstVisible.reset();
    decryptedVisible.reset();
    firstBatchesWithMissingKeys = 0;
    phases.clear();
    lateBuilds.clear();
    lateFrames.clear();
    frameSequence = 0;
    // Warmup can change native focus. Verify the current window immediately
    // before measurement instead of reusing the pre-warmup status snapshot.
    await const DesktopServices().invoke<void>('showWindow');
    await Future<void>.delayed(const Duration(milliseconds: 250));
    final measuringNative = await const DesktopServices().status();
    if (!measuringNative.focused) {
      throw StateError('Could not foreground the measured retention window.');
    }
    nativeFocused = measuringNative.focused;
    nativeFocusEvents.clear();
    nativeFocusLosses = 0;
    strictFocusLost = false;
    measuring = true;
    if (!kReleaseMode) {
      developer.registerExtension(
        'ext.bloat.retentionStats',
        (method, parameters) async => developer.ServiceExtensionResponse.result(
          jsonEncode({
            'type': 'RetentionStats',
            'builds': builds.report(),
            'late_builds_first_32': lateBuilds,
            'late_frames_last_64': lateFrames,
            'native_focus_events': nativeFocusEvents,
          }),
        ),
      );
    }
    binding.addTimingsCallback(timing);
    final start = DateTime.now().toUtc();
    final watch = Stopwatch()..start();
    final seconds =
        int.tryParse(config['BLOAT_RETENTION_SECONDS'] ?? '') ?? 1800;
    debugPrint(
      'BLOAT_RETENTION_START ${jsonEncode({'pid': pid, 'start': start.toIso8601String(), 'binding': 'WidgetsFlutterBinding', 'rooms': roomIds.length, 'joined_room_count': controller!.rooms.value.length, 'loaded_messages_target': int.tryParse(config['BLOAT_RETENTION_LOADED_MESSAGES'] ?? '') ?? 180, 'native_focused': measuringNative.focused, 'seconds': seconds, 'fixed_dataset': growth == null, 'timing_histogram_buckets': 1001})}',
    );
    progressTimer = Timer.periodic(const Duration(seconds: 30), (_) {
      if (!measuring) return;
      debugPrint(
        'BLOAT_RETENTION_PROGRESS ${jsonEncode({'elapsed': watch.elapsed.inSeconds, 'cycles': cycles, 'framework_errors': frameworkErrors, 'unhandled_async_errors': unhandledErrors, 'phase': phases.lastOrNull?.$2 ?? 'ready', 'growth': growth?.report(), 'builds': builds.report(), 'rasters': rasters.report()})}',
      );
    });
    while (watch.elapsed.inSeconds < seconds) {
      for (final id in roomIds) {
        if (strictFocusLost) {
          throw _ProbeFailure('strict_focus_loss');
        }
        if (!(await const DesktopServices().status()).focused) {
          if (config['BLOAT_RETENTION_REQUIRE_FOREGROUND'] == '1') {
            throw _ProbeFailure('foreground_required');
          }
          if (focusRecoveries.length >= 3) {
            throw _ProbeFailure('repeated_focus_loss');
          }
          phase('focus_recovery');
          final recovery = Stopwatch()..start();
          final entry = <String, Object>{
            'elapsed_seconds': watch.elapsed.inSeconds,
          };
          focusRecoveries.add(entry);
          await const DesktopServices().invoke<void>('showWindow');
          var focused = false;
          while (!focused && recovery.elapsed < const Duration(seconds: 2)) {
            await Future<void>.delayed(const Duration(milliseconds: 100));
            focused = (await const DesktopServices().status()).focused;
          }
          entry.addAll({
            'duration_micros': recovery.elapsedMicroseconds,
            'recovered': focused,
          });
          debugPrint('BLOAT_RETENTION_FOCUS_RECOVERY ${jsonEncode(entry)}');
          if (!focused) {
            throw _ProbeFailure('focus_recovery_failed');
          }
        }
        if (config['BLOAT_RETENTION_CANCEL_FILE'] != null &&
            File(config['BLOAT_RETENTION_CANCEL_FILE']!).existsSync()) {
          throw _ProbeFailure('cancelled_by_host');
        }
        await openRoom(id);
        ScrollableState? timelineScroll;
        EditableText? input;
        void inspect(Element element, [bool composer = false]) {
          composer = composer || element.widget is MessageComposer;
          if (element is StatefulElement &&
              element.state is ScrollableState &&
              (element.state as ScrollableState).position.axisDirection ==
                  AxisDirection.up) {
            timelineScroll = element.state as ScrollableState;
            // The composer is outside this scrollable. Avoid traversing every
            // message just to locate the two input targets used by the probe.
            return;
          }
          if (composer && element.widget is EditableText) {
            input = element.widget as EditableText;
            return;
          }
          element.visitChildElements((child) => inspect(child, composer));
        }

        final rootElement = binding.rootElement;
        if (rootElement != null) inspect(rootElement);
        final editor = input;
        if (timelineScroll == null || editor == null) {
          throw StateError(
            'The probe could not find its timeline and composer.',
          );
        }
        final scroll = timelineScroll?.position;
        if (scroll == null || !scroll.hasContentDimensions) {
          throw StateError('The measured timeline has no layout dimensions.');
        }
        phase('scroll');
        scroll.jumpTo(scroll.maxScrollExtent * .6);
        await Future<void>.delayed(const Duration(milliseconds: 100));
        scroll.jumpTo(0);
        scrollActions += 2;
        phase('composer');
        editor.controller.text = cycles.isEven
            ? 'Retention draft'
            : 'Retention draft edited';
        composerEdits++;
        // Let the real 250 ms visibility dwell mature, exercising read receipts
        // and encrypted workspace persistence as well as rapid navigation.
        phase('read_dwell');
        await Future<void>.delayed(
          Duration(
            milliseconds:
                int.tryParse(config['BLOAT_RETENTION_READ_DWELL_MS'] ?? '') ??
                300,
          ),
        );
        if (controller!.timeline.value.messages.length > 500) {
          throw StateError('Unbounded presentation window.');
        }
        await growth?.room(controller!.selection.value!);
      }
      final room = controller!.selection.value!;
      phase('event_context');
      await controller!.navigateToEvent(room, targets[room.id]!);
      await until(
        () =>
            !controller!.timeline.value.loading &&
            controller!.visibility.value.messages.any(
              (m) => m.eventId == targets[room.id],
            ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 100));
      phase('live_restore');
      await controller!.returnToLive();
      await until(() => !controller!.timeline.value.loading);
      await browseMedia();
      await growth?.cycle(cycles, watch.elapsed.inSeconds);
      cycles++;
      phase('settle');
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }
    if (frameworkErrors != 0 || unhandledErrors != 0) {
      throw StateError(
        'Framework or unhandled asynchronous errors occurred during the workload.',
      );
    }
    measuring = false;
    binding.removeTimingsCallback(timing);
    if (growth != null) {
      debugPrint('BLOAT_RETENTION_GROWTH ${jsonEncode(growth.report())}');
    }
    debugPrint(
      'BLOAT_RETENTION_MEDIA ${jsonEncode({'visits': mediaVisits, 'page_loads': mediaPageLoads, 'max_page': maxMediaPage, 'decoded_images': decodedImages, 'disposed_cache_checks': disposedMediaChecks, 'max_image_cache_bytes': maxImageCacheBytes, 'warmup_included': true})}',
    );
    debugPrint(
      'BLOAT_RETENTION_END ${jsonEncode({'pid': pid, 'end': DateTime.now().toUtc().toIso8601String(), 'seconds': watch.elapsed.inSeconds, 'framework_errors': frameworkErrors, 'unhandled_async_errors': unhandledErrors, 'cycles': cycles, 'switches': switches, 'scroll_actions': scrollActions, 'composer_edits': composerEdits, 'max_switch_with_pagination_micros': maxSwitchMicros, 'cached_switch_to_frame': cachedSwitches.report(), 'first_sdk_batch': firstBatches.report(), 'first_visible_messages': firstVisible.report(), 'first_decrypted_visible_messages': decryptedVisible.report(), 'first_batches_with_missing_keys': firstBatchesWithMissingKeys, 'builds': builds.report(), 'rasters': rasters.report(), 'frames_by_build_phase': phaseFrameReport(), 'late_builds_first_32': lateBuilds, 'late_frames_last_64': lateFrames, 'focus_recoveries': focusRecoveries, 'native_focus_loss_count': nativeFocusLosses, 'native_focus_events': nativeFocusEvents})}',
    );
    final hold =
        int.tryParse(config['BLOAT_RETENTION_DIAGNOSTIC_HOLD_SECONDS'] ?? '') ??
        0;
    if (hold > 0) {
      // Owned diagnostic processes only. Keep live allocations inspectable
      // after timing ends; normal runs always clean up immediately.
      debugPrint('BLOAT_RETENTION_DIAGNOSTIC_HOLD');
      await Future<void>.delayed(Duration(seconds: hold.clamp(0, 120)));
    }
  } catch (error) {
    measuring = false;
    failed = true;
    debugPrint(
      'Retention probe failed: ${error.runtimeType}; growth stage: ${growth?.stage ?? 'disabled'}',
    );
    debugPrint(
      'BLOAT_RETENTION_FAILURE ${jsonEncode({'code': switch (error) {
        _ProbeFailure e => e.code,
        GrowthFailure e => e.code,
        _ => error.runtimeType.toString(),
      }, if (error is GrowthFailure) 'details': error.details, 'phase': phases.lastOrNull?.$2 ?? 'setup', 'growth_stage': growth?.stage, 'media_visits': mediaVisits, 'media_page_loads': mediaPageLoads, 'max_media_page': maxMediaPage})}',
    );
    if (growth != null) {
      debugPrint('BLOAT_RETENTION_GROWTH ${jsonEncode(growth.report())}');
    }
    debugPrint(
      'BLOAT_RETENTION_ABORTED ${jsonEncode({'pid': pid, 'end': DateTime.now().toUtc().toIso8601String(), 'framework_errors': frameworkErrors, 'unhandled_async_errors': unhandledErrors, 'cycles': cycles, 'switches': switches, 'scroll_actions': scrollActions, 'composer_edits': composerEdits, 'first_sdk_batch': firstBatches.report(), 'first_visible_messages': firstVisible.report(), 'first_decrypted_visible_messages': decryptedVisible.report(), 'first_batches_with_missing_keys': firstBatchesWithMissingKeys, 'builds': builds.report(), 'rasters': rasters.report(), 'frames_by_build_phase': phaseFrameReport(), 'late_builds_first_32': lateBuilds, 'late_frames_last_64': lateFrames, 'focus_recoveries': focusRecoveries, 'native_focus_loss_count': nativeFocusLosses, 'native_focus_events': nativeFocusEvents})}',
    );
  } finally {
    progressTimer?.cancel();
    growth?.dispose();
    measuring = false;
    await nativeFocusObserver?.cancel();
    binding.removeTimingsCallback(timing);
    runApp(const SizedBox.shrink());
    await controller?.dispose();
    await backend?.logout();
    if (backend != null) {
      await vault.deleteArchivedStoreKey(backend.notificationAccountId);
    }
    await vault.delete();
    if (await Directory(root).exists()) {
      await Directory(root).delete(recursive: true);
    }
  }
  FlutterError.onError = previousFrameworkHandler;
  PlatformDispatcher.instance.onError = previousAsyncHandler;
  exit(failed || frameworkErrors != 0 || unhandledErrors != 0 ? 1 : 0);
}
