import 'dart:async';

import 'package:bloat/app/bloat_app.dart';
import 'package:bloat/app/connected_account.dart';
import 'package:bloat/app/desktop_shell.dart';
import 'package:bloat/app/quit_coordinator.dart';
import 'package:bloat/core/account_backend.dart';
import 'package:bloat/core/chat_backend.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/workspace.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'chat_controller_test.dart' show firstRoom;
import 'workspace_controller_test.dart' show WorkspaceTestBackend;
import 'support/generic_platform.dart';

class _Backend extends WorkspaceTestBackend implements ProcessExitBackend {
  _Backend(this.index)
    : super(
        WorkspaceSnapshot(
          selectedRoomId: firstRoom.id,
          drafts: {firstRoom.id: 'Draft $index'},
        ),
      );
  final int index;
  int starts = 0, closes = 0, commits = 0, snapshots = 0;
  bool signedOut = false;
  bool rejectSync = false;
  Completer<void>? cleanupGate;
  Completer<void>? snapshotGate;
  Completer<void>? logoutGate;
  @override
  String get userId => '@account$index:test';
  @override
  Stream<RoomListUpdate> watchRooms() {
    starts++;
    if (rejectSync) {
      return Stream.value(
        const RoomListUpdate(
          rooms: [firstRoom],
          status: ConnectionStatus.expired,
        ),
      );
    }
    return super.watchRooms();
  }

  @override
  Stream<TimelineBatch> watchTimeline(String roomId, int subscriptionId) {
    openedRooms.add(roomId);
    return Stream.value(
      TimelineBatch(
        subscriptionId: subscriptionId,
        sequence: 0,
        messages: [
          ChatMessage(
            id: 'same-event',
            senderId: '@peer:test',
            senderName: 'Peer',
            body: 'Message for account $index',
            timestamp: DateTime(2026),
          ),
        ],
      ),
    );
  }

  @override
  Future<void> prepareProcessExit() async {
    snapshots++;
    await snapshotGate?.future;
  }

  @override
  void commitProcessExit() {
    commits++;
  }

  @override
  Future<void> cancelProcessExit() async {}
  @override
  Future<void> logout() async {
    await logoutGate?.future;
    signedOut = true;
  }

  @override
  Future<void> shutdown() async {
    await cleanupGate?.future;
    closes++;
    await super.shutdown();
  }
}

DesktopShell _shell(WidgetTester tester) =>
    tester.widget<DesktopShell>(find.byType(DesktopShell));

Future<Object?> _exit(WidgetTester tester) async {
  Object? response;
  await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
    'flutter/platform',
    const JSONMethodCodec().encodeMethodCall(
      const MethodCall('System.requestAppExit'),
    ),
    (data) => response = const JSONMethodCodec().decodeEnvelope(data!),
  );
  return response;
}

void main() {
  useGenericPlatform();
  test(
    'a failed background save cancels every preparation before any commit',
    () async {
      final backends = List.generate(
        4,
        (index) => _Backend(index)..snapshotGate = Completer<void>(),
      );
      final controllers = backends.map(ChatController.new).toList();
      final quit = QuitCoordinator(
        controller: controllers.first,
        additionalAccounts: [
          for (final owner in controllers.skip(1))
            QuitAccount(controller: owner),
        ],
        onSaveFailure: (_) async => QuitDecision.keepOpen,
        disposeDesktop: false,
      );
      final result = quit.run();
      await Future<void>.delayed(Duration.zero);
      expect(
        backends.map((value) => value.snapshots),
        everyElement(1),
        reason: 'All four saves must begin while the first is still held',
      );
      for (final backend in backends.take(3)) {
        backend.snapshotGate!.complete();
      }
      backends.last.snapshotGate!.completeError(
        const ChatFailure('Storage is unavailable'),
      );
      expect(await result, isFalse);
      expect(backends.map((value) => value.commits), everyElement(0));
      for (final controller in controllers) {
        controller.saveDraft(firstRoom.id, 'Still usable after cancelled quit');
        expect(
          controller.draftFor(firstRoom.id),
          'Still usable after cancelled quit',
        );
        await controller.dispose();
      }
    },
  );

  for (final count in [1, 2, 3, 4]) {
    genericTestWidgets(
      '$count connected accounts retain their own chat and draft when switching',
      (tester) async {
        final backends = List.generate(count, _Backend.new);
        await tester.pumpWidget(BloatApp(initialBackends: backends));
        await tester.pumpAndSettle();
        final navigation = _shell(tester).navigation!;
        expect(navigation.accounts.length, count);
        expect(
          navigation.allRooms
              .where((entry) => entry.room.id == firstRoom.id)
              .length,
          count,
        );
        for (final backend in backends.reversed) {
          final opens = backend.openedRooms.length;
          navigation.selectAccount(backend.userId);
          await tester.pumpAndSettle();
          expect(_shell(tester).controller.backend, same(backend));
          expect(
            find.text('Message for account ${backend.index}'),
            findsOneWidget,
          );
          expect(
            _shell(tester).controller.draftFor(firstRoom.id),
            'Draft ${backend.index}',
          );
          expect(
            backend.openedRooms.length,
            opens,
            reason: 'Switching accounts must reuse the existing timeline',
          );
          for (final entry in navigation.accounts) {
            expect(
              entry.controller!.conversationObscured.value,
              entry.id != backend.userId,
            );
          }
        }
        expect(backends.map((value) => value.starts), everyElement(1));
        expect(backends.map((value) => value.closes), everyElement(0));
        await tester.pumpWidget(const SizedBox());
        await tester.pumpAndSettle();
        expect(backends.map((value) => value.closes), everyElement(1));
      },
    );
  }

  genericTestWidgets(
    'returning to Bloat reconnects a paused account while healthy accounts keep syncing',
    (tester) async {
      final paused = _Backend(0)..rejectSync = true;
      final healthy = _Backend(1);
      await tester.pumpWidget(BloatApp(initialBackends: [paused, healthy]));
      await tester.pumpAndSettle();
      final owner = _shell(tester).navigation!.accounts
          .firstWhere((account) => account.id == paused.userId)
          .controller!;
      for (final seconds in [2, 10, 30]) {
        await tester.pump(Duration(seconds: seconds));
      }
      await tester.pump();
      expect(owner.connection.value, ConnectionStatus.expired);
      expect(paused.starts, 4);
      expect(find.text('Retry connection'), findsOneWidget);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      paused.rejectSync = false;
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(owner.connection.value, ConnectionStatus.online);
      expect(paused.starts, 5);
      expect(healthy.starts, 1);
      expect(find.text('Retry connection'), findsNothing);
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
    },
    variant: TargetPlatformVariant.desktop(),
  );

  genericTestWidgets(
    'a stalled or failed account restore does not hold up a ready chat',
    (tester) async {
      final ready = _Backend(0), later = _Backend(1);
      final gate = Completer<ChatBackend?>();
      await tester.pumpWidget(
        BloatApp(
          loadAccounts: () async => [
            AccountRestoreRequest(
              id: ready.userId,
              userId: ready.userId,
              restore: () async => ready,
            ),
            AccountRestoreRequest(
              id: later.userId,
              userId: later.userId,
              restore: () => gate.future,
            ),
            AccountRestoreRequest(
              id: '@expired:test',
              userId: '@expired:test',
              restore: () async =>
                  throw const ChatFailure('Please sign in again.'),
            ),
          ],
        ),
      );
      await tester.pumpAndSettle();
      expect(_shell(tester).controller.backend, same(ready));
      expect(
        _shell(tester).navigation!.account(later.userId)!.restoring,
        isTrue,
      );
      expect(
        _shell(tester).navigation!.account('@expired:test')!.error,
        'Please sign in again.',
      );
      expect(find.text('Message for account 0'), findsOneWidget);
      gate.complete(later);
      await tester.pumpAndSettle();
      expect(_shell(tester).controller.backend, same(ready));
      expect(
        _shell(tester).navigation!.account(later.userId)!.controller!.backend,
        same(later),
      );
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
    },
  );

  genericTestWidgets(
    'signing out one account leaves the other accounts usable',
    (tester) async {
      final backends = List.generate(4, _Backend.new);
      await tester.pumpWidget(BloatApp(initialBackends: backends));
      await tester.pumpAndSettle();
      final navigation = _shell(tester).navigation!;
      await tester.runAsync(
        () => _shell(tester).onLogoutAccount!(backends.first.userId),
      );
      await tester.pumpAndSettle();
      expect(backends.first.signedOut, isTrue);
      expect(navigation.accounts.length, 3);
      for (final backend in backends.skip(1)) {
        expect(backend.signedOut, isFalse);
        expect(backend.closes, 0);
        navigation.selectAccount(backend.userId);
        await tester.pumpAndSettle();
        expect(
          find.text('Message for account ${backend.index}'),
          findsOneWidget,
        );
      }
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
    },
  );

  genericTestWidgets(
    'sign-out shows the account as removing while the server revokes it',
    (tester) async {
      final backends = List.generate(2, _Backend.new);
      final gate = backends.first.logoutGate = Completer<void>();
      await tester.pumpWidget(BloatApp(initialBackends: backends));
      await tester.pumpAndSettle();
      final navigation = _shell(tester).navigation!;
      final id = backends.first.userId;
      late Future<void> logout;
      await tester.runAsync(() async {
        logout = _shell(tester).onLogoutAccount!(id);
        await Future<void>.delayed(const Duration(milliseconds: 20));
      });
      await tester.pump();
      expect(backends.first.signedOut, isFalse);
      expect(navigation.account(id)!.removing, isTrue);
      gate.complete();
      await tester.runAsync(() => logout);
      await tester.pumpAndSettle();
      expect(backends.first.signedOut, isTrue);
      expect(navigation.account(id), isNull);
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
    },
  );

  genericTestWidgets(
    'four account quit saves concurrently without waiting for teardown',
    (tester) async {
      final backends = List.generate(
        4,
        (index) => _Backend(index)..cleanupGate = Completer<void>(),
      );
      await tester.pumpWidget(BloatApp(initialBackends: backends));
      await tester.pumpAndSettle();
      try {
        await tester.runAsync(() async {
          expect(
            await _exit(tester).timeout(const Duration(milliseconds: 300)),
            {'response': 'exit'},
          );
        });
        for (final backend in backends) {
          expect(backend.commits, 1);
          expect(backend.snapshots, 1);
          expect(backend.cleanupGate!.isCompleted, isFalse);
          expect(backend.saved!.drafts[firstRoom.id], 'Draft ${backend.index}');
        }
      } finally {
        for (final backend in backends) {
          backend.cleanupGate!.complete();
        }
        await tester.pumpWidget(const SizedBox());
        await tester.pumpAndSettle();
      }
    },
  );
}
