import 'dart:async';
import 'dart:ui' show AppExitResponse;

import 'package:bloat/app/bloat_app.dart';
import 'package:bloat/app/desktop_shell.dart';
import 'package:bloat/app/glass_widgets.dart';
import 'package:bloat/app/quit_coordinator.dart';
import 'package:bloat/core/account_backend.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/notification_coordinator.dart';
import 'package:bloat/core/read_coordinator.dart';
import 'package:bloat/platform/desktop_services.dart';
import 'package:bloat/platform/quit_presentation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'chat_controller_test.dart' show firstRoom;
import 'notification_coordinator_test.dart' show TestDesktop;
import 'concurrent_threads_test.dart' show PaneBackend;
import 'workspace_controller_test.dart' show WorkspaceTestBackend;
import 'support/generic_platform.dart';

const _cleanupFailure = ChatFailure('Synthetic final secure save failure');

class _Backend extends WorkspaceTestBackend implements CheckedShutdownBackend {
  Completer<void>? prepareGate, commitGate, cleanupGate;
  bool failPreparation = false;
  int failures = 0, shutdownAttempts = 0, closes = 0, commits = 0;

  @override
  Future<void> prepareShutdownChecked() async {
    await prepareGate?.future;
    if (failPreparation) throw _cleanupFailure;
  }

  @override
  Future<void> commitShutdown() async {
    commits++;
    await commitGate?.future;
  }

  @override
  Future<void> cancelShutdown() async {}

  @override
  Future<void> shutdown() async {
    shutdownAttempts++;
    await cleanupGate?.future;
    if (failures > 0) {
      failures--;
      throw _cleanupFailure;
    }
    closes++;
    await super.shutdown();
  }
}

class _NotifyingBackend extends _Backend implements NotificationBackend {
  @override
  String get notificationAccountId => 'quit-fixture';
  @override
  Stream<IncomingMessageNotification> watchNotifications() =>
      const Stream.empty();
  @override
  Future<void> markRoomRead(String roomId, String eventId) async {}
}

class _RegistrationDesktop extends TestDesktop {
  bool registrationAvailable = false;
  int registrations = 0;

  @override
  Future<T?> invoke<T>(String method, [Map<String, dynamic>? args]) async {
    if (method == 'accounts') {
      registrations++;
      if (!registrationAvailable) {
        throw const ChatFailure('Notification registration failed');
      }
    }
    return super.invoke<T>(method, args);
  }
}

class _PaneBackend extends PaneBackend {
  int failures = 0, attempts = 0;
  Completer<void>? cleanupGate;

  @override
  Future<PaneBackend> createTimelineView() async {
    final view = _PaneBackend();
    views.add(view);
    return view;
  }

  @override
  Future<void> shutdown() async {
    attempts++;
    await cleanupGate?.future;
    if (failures > 0) {
      failures--;
      throw _cleanupFailure;
    }
    await super.shutdown();
  }
}

class _Presentation extends QuitPresentation {
  bool userInitiated = false;
  VoidCallback? onReopen;
  int restores = 0, finishes = 0;

  @override
  void attach(VoidCallback onReopen) => this.onReopen = onReopen;
  @override
  void dispose() => onReopen = null;
  @override
  Future<void> begin() async {}
  @override
  Future<bool> isUserInitiated() async => userInitiated;
  @override
  Future<void> restore() async => restores++;
  @override
  Future<void> finish() async {
    finishes++;
    await restore();
  }

  void reopen() => onReopen!();
}

class _Reads extends ReadCoordinator {
  _Reads(super.controller);
  int closes = 0;
  @override
  Future<void> dispose() async {
    closes++;
    await super.dispose();
  }
}

class _Notifications extends NotificationCoordinator {
  _Notifications(super.controller);
  int closes = 0;
  @override
  Future<void> dispose({bool logout = false}) async {
    closes++;
    await super.dispose(logout: logout);
  }
}

class _Desktop extends DesktopServices {
  int closes = 0;
  @override
  Future<T?> invoke<T>(String method, [Map<String, dynamic>? args]) async {
    if (method == 'disposeNative') closes++;
    return null;
  }
}

Future<void> _advance(WidgetTester tester) async {
  for (var i = 0; i < 12; i++) {
    await tester.pump(const Duration(milliseconds: 10));
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
  }
}

void main() {
  useGenericPlatform();
  test(
    'cleanup retries failed owners without repeating successful steps',
    () async {
      final backend = _Backend()..failures = 2;
      final controller = ChatController(backend);
      final reads = _Reads(controller);
      final notifications = _Notifications(controller);
      final desktop = _Desktop();
      final quit = QuitCoordinator(
        controller: controller,
        reads: reads,
        notifications: notifications,
        desktop: desktop,
        onSaveFailure: (_) async => QuitDecision.keepOpen,
      );

      expect(await quit.run(), isTrue);
      // The detached error observer must not manufacture an ArgumentError from
      // Future.wait's Future<List<void>> when the original cleanup rejects.
      await expectLater(quit.cleanup, throwsA(same(_cleanupFailure)));
      expect(backend.shutdownAttempts, 1);
      expect([reads.closes, notifications.closes, desktop.closes], [1, 1, 1]);

      await expectLater(quit.finishCleanup(), throwsA(same(_cleanupFailure)));
      expect(backend.shutdownAttempts, 2);
      backend.cleanupGate = Completer<void>();
      final first = quit.finishCleanup();
      final concurrent = quit.finishCleanup();
      expect(identical(first, concurrent), isTrue);
      await Future<void>.delayed(Duration.zero);
      expect(backend.shutdownAttempts, 3);
      backend.cleanupGate!.complete();
      await first;
      await concurrent;
      await quit.finishCleanup();
      expect(backend.closes, 1);
      expect(backend.shutdownAttempts, 3);
      expect([reads.closes, notifications.closes, desktop.closes], [1, 1, 1]);
    },
  );

  test(
    'controller retries captured pane and backend owners after UI disposal',
    () async {
      final backend = _PaneBackend()..failures = 2;
      final controller = ChatController(backend)..start();
      await controller.selectRoom(firstRoom);
      await controller.openThread(firstRoom, r'$thread');
      final pane = controller.threadPanel.value!;
      final view = backend.views.single as _PaneBackend..failures = 1;

      await expectLater(controller.dispose(), throwsA(same(_cleanupFailure)));
      expect(backend.attempts, 1);
      expect(view.attempts, 1);
      expect(
        backend.timelines.values.every((stream) => !stream.hasListener),
        isTrue,
      );
      expect(
        view.timelines.values.every((stream) => !stream.hasListener),
        isTrue,
      );
      expect(() => controller.timeline.addListener(() {}), throwsFlutterError);
      expect(() => pane.timeline.addListener(() {}), throwsFlutterError);

      await expectLater(controller.dispose(), throwsA(same(_cleanupFailure)));
      expect(backend.attempts, 2);
      expect(view.attempts, 2);
      expect(view.shutdowns, 1);
      backend.cleanupGate = Completer<void>();
      final first = controller.dispose();
      final concurrent = controller.dispose();
      expect(identical(first, concurrent), isTrue);
      await Future<void>.delayed(Duration.zero);
      backend.cleanupGate!.complete();
      await first;
      await concurrent;
      await controller.dispose();
      expect(backend.attempts, 3);
      expect(backend.shutdowns, 1);
      expect(view.attempts, 2);
    },
  );

  genericTestWidgets(
    'committed reopen retries native notification scopes before restore',
    (tester) async {
      final backend = _NotifyingBackend()..commitGate = Completer<void>();
      final presentation = _Presentation();
      final desktop = _RegistrationDesktop();
      int? registrationsAtRestore;
      await tester.pumpWidget(
        BloatApp(
          initialBackend: backend,
          desktopServices: desktop,
          quitPresentation: presentation,
          restoreSession: () async {
            registrationsAtRestore = desktop.registrations;
            return WorkspaceTestBackend();
          },
        ),
      );
      await tester.pumpAndSettle();
      expect(desktop.registrations, greaterThan(0));
      final exit = tester.binding.handleRequestAppExit();
      await tester.pump();
      expect(backend.commits, 1);
      presentation.reopen();
      backend.commitGate!.complete();
      await _advance(tester);
      expect(await exit, AppExitResponse.cancel);
      expect(registrationsAtRestore, isNull);
      final failed = desktop.registrations;
      desktop.registrationAvailable = true;
      await tester.tap(find.text('Retry'));
      await _advance(tester);
      expect(registrationsAtRestore, greaterThan(failed));
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
      unawaited(desktop.eventStream.close());
    },
  );

  genericTestWidgets(
    'committed reopen retries cleanup before restoring one account',
    (tester) async {
      final backend = _Backend()
        ..commitGate = Completer<void>()
        ..failures = 2;
      final presentation = _Presentation();
      var restores = 0;
      int? closesAtRestore;
      await tester.pumpWidget(
        BloatApp(
          initialBackend: backend,
          quitPresentation: presentation,
          restoreSession: () async {
            closesAtRestore = backend.closes;
            restores++;
            return WorkspaceTestBackend();
          },
        ),
      );
      await tester.pumpAndSettle();
      final exit = tester.binding.handleRequestAppExit();
      await tester.pump();
      expect(backend.commits, 1);
      presentation.reopen();
      backend.commitGate!.complete();
      await _advance(tester);
      expect(await exit, AppExitResponse.cancel);
      expect(find.text(_cleanupFailure.message), findsOneWidget);
      expect(find.byType(DesktopShell), findsNothing);
      expect(restores, 0);

      await tester.tap(find.text('Retry'));
      await _advance(tester);
      expect(find.text(_cleanupFailure.message), findsOneWidget);
      expect(backend.shutdownAttempts, 2);
      expect(restores, 0);

      backend.cleanupGate = Completer<void>();
      final retry = tester
          .widget<BloatButton>(
            find.ancestor(
              of: find.text('Retry'),
              matching: find.byType(BloatButton),
            ),
          )
          .onPressed!;
      retry();
      retry();
      await tester.pump();
      expect(backend.shutdownAttempts, 3);
      expect(restores, 0);
      backend.cleanupGate!.complete();
      await _advance(tester);
      expect(backend.closes, 1);
      expect(restores, 1);
      expect(closesAtRestore, 1);
      expect(find.byType(DesktopShell), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
    },
  );

  for (final userInitiated in [false, true]) {
    genericTestWidgets('save failure policy for userInitiated=$userInitiated', (
      tester,
    ) async {
      final backend = _Backend()..failPreparation = true;
      final presentation = _Presentation()..userInitiated = userInitiated;
      await tester.pumpWidget(
        BloatApp(initialBackend: backend, quitPresentation: presentation),
      );
      await tester.pumpAndSettle();
      final exit = tester.binding.handleRequestAppExit();
      await _advance(tester);
      if (userInitiated) {
        expect(await exit, AppExitResponse.exit);
        expect(presentation.restores, 0);
        expect(find.text('Changes could not be saved'), findsNothing);
      } else {
        expect(presentation.restores, 1);
        expect(find.text('Changes could not be saved'), findsOneWidget);
        await tester.tap(find.text('Keep open'));
        await _advance(tester);
        expect(await exit, AppExitResponse.cancel);
        expect(backend.shutdownAttempts, 0);
      }
      backend.failPreparation = false;
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });
  }

  genericTestWidgets(
    'explicit reopen cancels user quit even when preparation fails',
    (tester) async {
      final backend = _Backend()
        ..prepareGate = Completer<void>()
        ..failPreparation = true;
      final presentation = _Presentation()..userInitiated = true;
      await tester.pumpWidget(
        BloatApp(initialBackend: backend, quitPresentation: presentation),
      );
      await tester.pumpAndSettle();
      final exit = tester.binding.handleRequestAppExit();
      await tester.pump();
      presentation.reopen();
      backend.prepareGate!.complete();
      await _advance(tester);
      expect(await exit, AppExitResponse.cancel);
      expect(backend.shutdownAttempts, 0);
      expect(find.text('Changes could not be saved'), findsNothing);
      expect(find.byType(DesktopShell), findsOneWidget);
      backend.failPreparation = false;
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
    },
  );

  genericTestWidgets(
    'fresh user quit exits while committed reopen cleanup is held',
    (tester) async {
      final backend = _Backend()
        ..commitGate = Completer<void>()
        ..cleanupGate = Completer<void>();
      final presentation = _Presentation();
      var restores = 0;
      await tester.pumpWidget(
        BloatApp(
          initialBackend: backend,
          quitPresentation: presentation,
          restoreSession: () async {
            restores++;
            return WorkspaceTestBackend();
          },
        ),
      );
      await tester.pumpAndSettle();
      final firstExit = tester.binding.handleRequestAppExit();
      await tester.pump();
      presentation.reopen();
      backend.commitGate!.complete();
      await _advance(tester);
      expect(await firstExit, AppExitResponse.cancel);
      expect(restores, 0);
      expect(presentation.finishes, 1);

      presentation.userInitiated = true;
      expect(await tester.binding.handleRequestAppExit(), AppExitResponse.exit);
      expect(presentation.finishes, 1);
      backend.cleanupGate!.complete();
      await _advance(tester);
      expect(restores, 0);
      expect(backend.closes, 1);
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    },
  );
}
