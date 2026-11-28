import 'dart:async';
import 'dart:ui' show AppExitResponse;

import 'package:bloat/app/bloat_app.dart';
import 'package:bloat/app/desktop_shell.dart';
import 'package:bloat/core/account_backend.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/platform/desktop_services.dart';
import 'package:bloat/platform/quit_presentation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'chat_controller_test.dart' show firstRoom, secondRoom;
import 'notification_coordinator_test.dart'
    show NotificationTestBackend, TestDesktop;
import 'support/generic_platform.dart';

class _Backend extends NotificationTestBackend
    implements CheckedShutdownBackend {
  final preparation = Completer<void>();
  bool preparing = false;
  int notificationSubscriptions = 0;
  @override
  Stream<IncomingMessageNotification> watchNotifications() {
    notificationSubscriptions++;
    return super.watchNotifications();
  }

  @override
  Future<void> prepareShutdownChecked() async {
    preparing = true;
    await preparation.future;
  }

  @override
  Future<void> cancelShutdown() async {}
  @override
  Future<void> commitShutdown() async {}
  @override
  Stream<TimelineBatch> watchTimeline(String roomId, int subscriptionId) =>
      Stream.value(
        TimelineBatch(
          subscriptionId: subscriptionId,
          sequence: 0,
          messages: const [],
        ),
      );
}

class _Desktop extends TestDesktop {
  bool nativeQuit = false;
  Future<void>? statusGate;
  @override
  Future<DesktopStatus> status() async {
    await statusGate;
    return super.status();
  }

  @override
  Future<T?> invoke<T>(String method, [Map<String, dynamic>? args]) {
    if (method == 'takeOpens' && nativeQuit) {
      return Future.value(<dynamic>[] as T);
    }
    return super.invoke<T>(method, args);
  }
}

class _Presentation extends QuitPresentation {
  _Presentation(this.desktop, this.nativeQueue);
  final _Desktop desktop;
  final bool nativeQueue;
  final finishing = Completer<void>();
  VoidCallback? reopen;
  bool finishStarted = false;
  @override
  void attach(VoidCallback onReopen) => reopen = onReopen;
  @override
  void dispose() {}
  @override
  Future<bool> isUserInitiated() async => false;
  @override
  Future<void> begin() async => desktop.nativeQuit = nativeQueue;
  @override
  Future<void> finish() async {
    finishStarted = true;
    desktop.nativeQuit = false;
    if (nativeQueue) {
      desktop.eventStream.add(
        const NotificationActionsAvailable(newAction: false),
      );
    }
    await finishing.future;
  }
}

void main() {
  useGenericPlatform();
  for (final releaseDuringQuit in [true, false]) {
    genericTestWidgets(
      'cancelled quit resumes notification startup completing ${releaseDuringQuit ? 'during' : 'after'} quit',
      (tester) async {
        final backend = _Backend(), desktop = _Desktop();
        final status = Completer<void>();
        desktop.statusGate = status.future;
        final presentation = _Presentation(desktop, false);
        await tester.pumpWidget(
          BloatApp(
            initialBackend: backend,
            desktopServices: desktop,
            quitPresentation: presentation,
          ),
        );
        await tester.pumpAndSettle();
        expect(backend.incoming.hasListener, isFalse);
        final exiting = tester.binding.handleRequestAppExit();
        await tester.pump();
        expect(backend.preparing, isTrue);
        if (releaseDuringQuit) {
          desktop.statusGate = null;
          status.complete();
          await tester.pump();
        }
        expect(backend.incoming.hasListener, isFalse);
        presentation.reopen!();
        backend.preparation.complete();
        presentation.finishing.complete();
        await tester.pumpAndSettle();
        expect(await exiting, AppExitResponse.cancel);
        if (!releaseDuringQuit) {
          expect(backend.incoming.hasListener, isFalse);
          desktop.statusGate = null;
          status.complete();
          await tester.pumpAndSettle();
        }
        expect(backend.incoming.hasListener, isTrue);
        expect(backend.notificationSubscriptions, 1);
        backend.incoming.add(
          IncomingMessageNotification(
            roomId: secondRoom.id,
            eventId: 'after-cancelled-quit',
            roomName: secondRoom.name,
            senderId: '@peer:test',
            senderName: 'Peer',
            timestamp: DateTime.now(),
            body: 'Still connected',
          ),
        );
        await tester.pump(const Duration(milliseconds: 400));
        expect(desktop.delivered.single['event'], 'after-cancelled-quit');
        await tester.pumpWidget(const SizedBox());
        await tester.pumpAndSettle();
        await backend.incoming.close();
        await desktop.eventStream.close();
        expect(tester.takeException(), isNull);
      },
    );
  }

  for (final nativeQueue in [false, true]) {
    genericTestWidgets(
      'cancelled quit retries an action retained ${nativeQueue ? 'natively' : 'in Dart'} after the app unblocks',
      (tester) async {
        final backend = _Backend(), desktop = _Desktop();
        final presentation = _Presentation(desktop, nativeQueue);
        await tester.pumpWidget(
          BloatApp(
            initialBackend: backend,
            desktopServices: desktop,
            quitPresentation: presentation,
          ),
        );
        await tester.pumpAndSettle();
        final controller = tester
            .widget<DesktopShell>(find.byType(DesktopShell))
            .controller;
        await controller.selectRoom(firstRoom, userInitiated: false);
        await tester.pumpAndSettle();
        final exiting = tester.binding.handleRequestAppExit();
        await tester.pump();
        expect(backend.preparing, isTrue);
        desktop.opens.add({
          'account': backend.notificationAccountId,
          'room': secondRoom.id,
        });
        desktop.eventStream.add(const NotificationActionsAvailable());
        await tester.pump();
        presentation.reopen!();
        backend.preparation.complete();
        await tester.pump();
        expect(presentation.finishStarted, isTrue);
        expect(controller.selection.value?.id, firstRoom.id);
        presentation.finishing.complete();
        await tester.pumpAndSettle();
        expect(await exiting, AppExitResponse.cancel);
        expect(controller.selection.value?.id, secondRoom.id);
        expect(desktop.opens, isEmpty);
        await tester.pumpWidget(const SizedBox());
        await tester.pumpAndSettle();
        await backend.incoming.close();
        await desktop.eventStream.close();
        expect(tester.takeException(), isNull);
      },
    );
  }
}
