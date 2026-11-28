import 'dart:async';

import 'package:bloat/app/bloat_app.dart';
import 'package:bloat/app/desktop_shell.dart';
import 'package:bloat/core/account_backend.dart';
import 'package:bloat/core/models.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'chat_controller_test.dart' show firstRoom, secondRoom;
import 'workspace_controller_test.dart' show WorkspaceTestBackend;
import 'support/generic_platform.dart';

class _Backend extends WorkspaceTestBackend implements CheckedShutdownBackend {
  final history = Completer<bool>();
  Completer<void>? cleanup;
  int commits = 0;

  @override
  Future<bool> loadEarlier(int subscriptionId) => history.future;
  @override
  Future<void> prepareShutdownChecked() async {}
  @override
  Future<void> cancelShutdown() async {}
  @override
  Future<void> commitShutdown() async => commits++;
  @override
  Future<void> shutdown() async {
    await cleanup?.future;
    await super.shutdown();
  }
}

class _RefreshingBackend extends _Backend implements ProcessExitBackend {
  int snapshots = 0;
  bool failSave = false;
  int cancellations = 0;
  @override
  Future<void> prepareShutdownChecked() =>
      throw StateError('Quit waited for refresh');
  @override
  Future<void> prepareProcessExit() async {
    snapshots++;
    if (failSave) throw const ChatFailure('Synthetic local save failure');
  }

  @override
  void commitProcessExit() => commits++;
  @override
  Future<void> cancelProcessExit() async => cancellations++;
}

Future<Object?> _requestExit(WidgetTester tester) async {
  Object? response;
  await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
    'flutter/platform',
    const JSONMethodCodec().encodeMethodCall(
      const MethodCall('System.requestAppExit'),
    ),
    (data) => response = data == null
        ? null
        : const JSONMethodCodec().decodeEnvelope(data),
  );
  return response;
}

void main() {
  useGenericPlatform();
  genericTestWidgets(
    'process quit uses local credentials while full refresh teardown is held',
    (tester) async {
      final backend = _RefreshingBackend()..cleanup = Completer<void>();
      await tester.pumpWidget(BloatApp(initialBackend: backend));
      await tester.pumpAndSettle();
      final controller = tester
          .widget<DesktopShell>(find.byType(DesktopShell))
          .controller;
      controller.saveDraft(firstRoom.id, 'Save before leaving refresh behind');
      try {
        await tester.runAsync(() async {
          expect(
            await _requestExit(tester)
                .timeout(const Duration(milliseconds: 300)),
            {'response': 'exit'},
          );
        });
        expect(backend.cleanup!.isCompleted, isFalse);
        expect(backend.snapshots, 1);
        expect(backend.commits, 1);
        expect(
          backend.saved!.drafts[firstRoom.id],
          'Save before leaving refresh behind',
        );
      } finally {
        backend.cleanup!.complete();
        await tester.runAsync(controller.dispose);
        await tester.pumpWidget(const SizedBox());
        await tester.pumpAndSettle();
      }
    },
  );

  genericTestWidgets(
    'failed local session snapshot cancels process quit and stays retryable',
    (tester) async {
      final backend = _RefreshingBackend()..failSave = true;
      await tester.pumpWidget(BloatApp(initialBackend: backend));
      await tester.pumpAndSettle();
      final exit = _requestExit(tester);
      await tester.pumpAndSettle();
      expect(backend.commits, 0);
      expect(backend.cancellations, 1);
      expect(find.text('Changes could not be saved'), findsOneWidget);
      backend.failSave = false;
      await tester.tap(find.text('Retry saving'));
      await tester.pumpAndSettle();
      expect(await exit, {'response': 'exit'});
      expect(backend.commits, 1);
      expect(backend.snapshots, 2);
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
    },
  );
  for (final stalled in ['history', 'navigation', 'cleanup']) {
    genericTestWidgets('quit responds within 300 ms with stalled $stalled', (
      tester,
    ) async {
      final backend = _Backend();
      await tester.pumpWidget(BloatApp(initialBackend: backend));
      await tester.pumpAndSettle();
      final controller = tester
          .widget<DesktopShell>(find.byType(DesktopShell))
          .controller;
      await controller.selectRoom(firstRoom);
      backend.timelines[controller.timelineGeneration]!.add(
        TimelineBatch(
          subscriptionId: controller.timelineGeneration,
          sequence: 0,
          messages: const [],
        ),
      );
      await tester.pump();
      controller.saveDraft(firstRoom.id, 'Must survive quick quit');
      Future<void>? outstanding;
      Completer<void>? navigation;
      if (stalled == 'history') outstanding = controller.loadEarlier();
      if (stalled == 'navigation') {
        navigation = Completer<void>();
        backend.closeGates[controller.timelineGeneration] = navigation;
        outstanding = controller.selectRoom(secondRoom);
      }
      if (stalled == 'cleanup') backend.cleanup = Completer<void>();
      Future<Object?>? request;
      try {
        final elapsed = await tester.runAsync(() async {
          final clock = Stopwatch()..start();
          request = _requestExit(tester);
          expect(await request!.timeout(const Duration(milliseconds: 300)), {
            'response': 'exit',
          });
          return clock.elapsed;
        });
        expect(tester.takeException(), isNull);
        expect(elapsed, isNotNull);
        expect(elapsed!.inMilliseconds, lessThan(300));
        expect(backend.commits, 1);
        expect(backend.saved!.drafts[firstRoom.id], 'Must survive quick quit');
      } finally {
        backend.history.complete(true);
        navigation?.complete();
        backend.cleanup?.complete();
        await tester.runAsync(() async {
          await outstanding;
          await request;
          await controller.dispose();
        });
        await tester.pumpWidget(const SizedBox());
        await tester.pumpAndSettle();
      }
    });
  }
}
