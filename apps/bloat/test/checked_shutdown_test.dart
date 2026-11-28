import 'dart:async';

import 'package:bloat/app/bloat_app.dart';
import 'package:bloat/app/desktop_shell.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/account_backend.dart';
import 'package:bloat/core/workspace.dart';
import 'package:bloat/platform/session_persistence.dart';
import 'package:bloat/platform/session_vault.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'workspace_controller_test.dart' show WorkspaceTestBackend;
import 'thread_panes_test.dart' show settleController;
import 'support/generic_platform.dart';

StoredAccount saved(String session) => StoredAccount(
  storeId: 'a' * 32,
  storeSecret: 'b' * 64,
  homeserver: 'https://example.test',
  userId: '@test:example.test',
  deviceId: 'DEVICE',
  sessionJson: session,
);

class _Vault extends SessionVault {
  bool locked = true;
  Completer<void>? gate;
  final writes = <String>[];
  @override
  Future<void> write(StoredAccount account) async {
    await gate?.future;
    if (locked) throw StateError('synthetic locked vault');
    writes.add(account.sessionJson);
  }
}

class _Backend extends WorkspaceTestBackend
    implements CheckedShutdownBackend, SessionPersistenceBackend {
  _Backend(this.vault) : writer = SessionPersistence(saved('initial'), vault);
  final _Vault vault;
  final SessionPersistence writer;
  int preparations = 0, shutdowns = 0, oldFlushes = 0;
  int commits = 0, cancellations = 0;
  bool prepared = false;
  bool workspaceLocked = false;
  @override
  Future<void> saveWorkspace(WorkspaceSnapshot value) async {
    if (workspaceLocked) throw StateError('synthetic workspace write failure');
    await super.saveWorkspace(value);
  }

  @override
  Future<void> flushSessionChecked() async {
    oldFlushes++;
  }

  @override
  Future<void> prepareShutdownChecked() async {
    preparations++;
    writer.update(saved('final-$preparations'));
    await writer.flushChecked();
    prepared = true;
  }

  @override
  Future<void> commitShutdown() async {
    if (!prepared) throw StateError('Commit requires a saved final record.');
    commits++;
  }

  @override
  Future<void> cancelShutdown() async {
    prepared = false;
    cancellations++;
  }

  @override
  Future<void> shutdown() async {
    shutdowns++;
    if (!prepared) {
      throw StateError('No owner teardown before secure final save.');
    }
    await writer.close();
    await super.shutdown();
  }
}

Future<void> requestExit(WidgetTester tester) =>
    tester.binding.defaultBinaryMessenger.handlePlatformMessage(
      'flutter/platform',
      const JSONMethodCodec().encodeMethodCall(
        const MethodCall('System.requestAppExit'),
      ),
      (_) {},
    );

void main() {
  useGenericPlatform();
  genericTestWidgets(
    'late final-record save failure keeps quit retryable and controller live',
    (tester) async {
      final vault = _Vault();
      final backend = _Backend(vault);
      await tester.pumpWidget(BloatApp(initialBackend: backend));
      await tester.pumpAndSettle();
      final controller = tester
          .widget<DesktopShell>(find.byType(DesktopShell))
          .controller;
      final room = controller.rooms.value.first.id;
      controller.saveDraft(room, 'keep this ordinary draft');
      final first = requestExit(tester);
      await tester.pumpAndSettle();
      expect(find.text('Changes could not be saved'), findsOneWidget);
      expect(backend.shutdowns, 0);
      expect(backend.oldFlushes, 0);
      expect(vault.writes, isEmpty);
      await tester.tap(find.text('Keep open'));
      await tester.pumpAndSettle();
      await settleController(tester, first);
      controller.saveDraft(room, 'still usable after failed quit');
      expect(controller.draftFor(room), 'still usable after failed quit');
      vault.locked = false;
      final second = requestExit(tester);
      await tester.pumpAndSettle();
      await settleController(tester, second);
      expect(find.text('Changes could not be saved'), findsNothing);
      expect(backend.commits, 1);
      expect(backend.shutdowns, 1);
      expect(backend.preparations, 2);
      expect(backend.shutdowns, 1);
      expect(vault.writes.last, 'final-2');
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
    },
  );

  genericTestWidgets('a delayed final secure write completes before teardown', (
    tester,
  ) async {
    final vault = _Vault()
      ..locked = false
      ..gate = Completer<void>();
    final backend = _Backend(vault);
    await tester.pumpWidget(BloatApp(initialBackend: backend));
    await tester.pumpAndSettle();
    final exit = requestExit(tester);
    await tester.pump();
    expect(backend.shutdowns, 0);
    expect(vault.writes, isEmpty);
    vault.gate!.complete();
    await tester.pumpAndSettle();
    await settleController(tester, exit);
    expect(find.text('Changes could not be saved'), findsNothing);
    expect(backend.commits, 1);
    expect(backend.shutdowns, 1);
    expect(vault.writes, ['final-1']);
    expect(backend.shutdowns, 1);
    expect(backend.commits, 1);
    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
  });

  genericTestWidgets(
    'workspace changes during secure save are checked before commit',
    (tester) async {
      final vault = _Vault()
        ..locked = false
        ..gate = Completer<void>();
      final backend = _Backend(vault);
      await tester.pumpWidget(BloatApp(initialBackend: backend));
      await tester.pumpAndSettle();
      final controller = tester
          .widget<DesktopShell>(find.byType(DesktopShell))
          .controller;
      final room = controller.rooms.value.first.id;
      final exit = requestExit(tester);
      await tester.pump();
      backend.workspaceLocked = true;
      controller.saveDraft(room, 'arrived while secure write was pending');
      vault.gate!.complete();
      await tester.pumpAndSettle();
      expect(find.text('Changes could not be saved'), findsOneWidget);
      expect(backend.commits, 0);
      expect(backend.shutdowns, 0);
      expect(backend.cancellations, 1);
      await tester.tap(find.text('Keep open'));
      await tester.pumpAndSettle();
      await settleController(tester, exit);
      expect(
        controller.draftFor(room),
        'arrived while secure write was pending',
      );
      backend.workspaceLocked = false;
      final retry = requestExit(tester);
      await tester.pumpAndSettle();
      await settleController(tester, retry);
      expect(find.text('Changes could not be saved'), findsNothing);
      expect(backend.commits, 1);
      expect(backend.shutdowns, 1);
      expect(
        backend.saved?.drafts[room],
        'arrived while secure write was pending',
      );
      expect(backend.commits, 1);
      expect(backend.shutdowns, 1);
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
    },
  );
}
