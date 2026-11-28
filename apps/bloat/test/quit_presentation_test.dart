import 'dart:async';

import 'package:bloat/app/bloat_app.dart';
import 'package:bloat/app/desktop_shell.dart';
import 'package:bloat/core/account_backend.dart';
import 'package:bloat/core/workspace.dart';
import 'package:bloat/platform/quit_presentation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'chat_controller_test.dart' show firstRoom;
import 'workspace_controller_test.dart' show WorkspaceTestBackend;
import 'thread_panes_test.dart' show settleController;
import 'support/generic_platform.dart';

class _Presentation extends QuitPresentation {
  void Function()? onReopen;
  bool hidden = false;
  int withdrawals = 0;
  @override
  void attach(void Function() callback) => onReopen = callback;
  @override
  void dispose() => onReopen = null;
  @override
  Future<void> begin() async {
    hidden = true;
    withdrawals++;
  }

  @override
  Future<void> restore() async => hidden = false;
  @override
  Future<void> finish() => restore();
  void reopen() {
    hidden = false;
    onReopen!();
  }
}

class _Backend extends WorkspaceTestBackend implements CheckedShutdownBackend {
  Completer<void>? saveGate, prepareGate, commitGate, cleanupGate;
  int preparations = 0, commits = 0, cancels = 0, closes = 0;
  bool failed = false;
  @override
  Future<void> saveWorkspace(WorkspaceSnapshot value) async {
    await saveGate?.future;
    await super.saveWorkspace(value);
  }

  @override
  Future<void> prepareShutdownChecked() async {
    preparations++;
    await prepareGate?.future;
    if (failed) throw StateError('Synthetic locked vault');
  }

  @override
  Future<void> cancelShutdown() async => cancels++;
  @override
  Future<void> commitShutdown() async {
    commits++;
    await commitGate?.future;
  }

  @override
  Future<void> shutdown() async {
    await cleanupGate?.future;
    closes++;
    await super.shutdown();
  }
}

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
  for (final stage in ['workspace', 'credentials']) {
    for (final reopen in [false, true]) {
      genericTestWidgets('withdraws before held $stage; reopen=$reopen', (
        tester,
      ) async {
        final backend = _Backend();
        final presentation = _Presentation();
        await tester.pumpWidget(
          BloatApp(initialBackend: backend, quitPresentation: presentation),
        );
        await tester.pumpAndSettle();
        final controller = tester
            .widget<DesktopShell>(find.byType(DesktopShell))
            .controller;
        final gate = Completer<void>();
        if (stage == 'workspace') backend.saveGate = gate;
        if (stage == 'credentials') backend.prepareGate = gate;
        controller.saveDraft(firstRoom.id, 'Retain through background save');
        var completed = false;
        final exit = _exit(tester).whenComplete(() => completed = true);
        await tester.pump();
        expect(presentation.hidden, isTrue);
        expect(backend.commits, 0);
        await tester.pump(const Duration(seconds: 2));
        expect(completed, isFalse);
        if (reopen) {
          presentation.reopen();
          await tester.pump();
          expect(find.text('Finishing an earlier save…'), findsOneWidget);
        }
        gate.complete();
        await tester.pumpAndSettle();
        expect(await exit, {'response': reopen ? 'cancel' : 'exit'});
        expect(backend.commits, reopen ? 0 : 1);
        if (reopen) {
          expect(presentation.hidden, isFalse);
          expect(controller.preparingShutdown, isFalse);
          expect(
            controller.saveDraft(firstRoom.id, 'Editable after reopening'),
            isTrue,
          );
        } else {
          expect(
            backend.saved!.drafts[firstRoom.id],
            'Retain through background save',
          );
        }
        await tester.pumpWidget(const SizedBox());
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      });
    }
  }

  genericTestWidgets('save failure restores window; retry withdraws it again', (
    tester,
  ) async {
    final backend = _Backend()..failed = true;
    final presentation = _Presentation();
    await tester.pumpWidget(
      BloatApp(initialBackend: backend, quitPresentation: presentation),
    );
    await tester.pumpAndSettle();
    final exit = _exit(tester);
    await tester.pumpAndSettle();
    expect(find.text('Changes could not be saved'), findsOneWidget);
    expect(presentation.hidden, isFalse);
    presentation.reopen();
    await tester.pump();
    expect(find.text('Finishing an earlier save…'), findsNothing);
    final duplicate = _exit(tester);
    await tester.pump();
    expect(presentation.withdrawals, 1);
    backend.failed = false;
    await tester.tap(find.text('Retry saving'));
    await tester.pumpAndSettle();
    expect(await exit, {'response': 'exit'});
    expect(await duplicate, {'response': 'exit'});
    expect(presentation.hidden, isTrue);
    expect(presentation.withdrawals, 2);
    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
  });

  genericTestWidgets(
    'reopen during commit waits for old owner before restoring',
    (tester) async {
      final backend = _Backend()
        ..commitGate = Completer<void>()
        ..cleanupGate = Completer<void>();
      final presentation = _Presentation();
      var restores = 0;
      int? closesAtRestore;
      final restoredReady = Completer<void>();
      await tester.pumpWidget(
        BloatApp(
          initialBackend: backend,
          quitPresentation: presentation,
          restoreSession: () async {
            closesAtRestore = backend.closes;
            restores++;
            restoredReady.complete();
            return WorkspaceTestBackend(backend.saved!);
          },
        ),
      );
      await tester.pumpAndSettle();
      final controller = tester
          .widget<DesktopShell>(find.byType(DesktopShell))
          .controller;
      controller.saveDraft(firstRoom.id, 'Survive committed reopen');
      final exit = _exit(tester);
      await tester.pump();
      expect(backend.commits, 1);
      presentation.reopen();
      backend.commitGate!.complete();
      await tester.pump();
      expect(restores, 0);
      expect(find.text('Finishing an earlier save…'), findsOneWidget);
      backend.cleanupGate!.complete();
      await tester.pump(const Duration(milliseconds: 20));
      await settleController(tester, controller.dispose());
      await settleController(tester, restoredReady.future);
      await tester.pump();
      expect(await exit, {'response': 'cancel'});
      expect(restores, 1);
      expect(closesAtRestore, 1);
      final restored = tester
          .widget<DesktopShell>(find.byType(DesktopShell))
          .controller;
      expect(restored.draftFor(firstRoom.id), 'Survive committed reopen');
      expect(presentation.hidden, isFalse);
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    },
  );
}
