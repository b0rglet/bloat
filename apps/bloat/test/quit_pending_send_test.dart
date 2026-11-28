import 'dart:async';

import 'package:bloat/app/bloat_app.dart';
import 'package:bloat/app/desktop_shell.dart';
import 'package:bloat/app/quit_coordinator.dart';
import 'package:bloat/core/account_backend.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/workspace.dart';
import 'package:bloat/platform/quit_presentation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'chat_controller_test.dart' show firstRoom;
import 'concurrent_threads_test.dart' show PaneBackend;
import 'composition_restore_test.dart' show PersistentActions;
import 'message_actions_controller_test.dart' show actionMessage;
import 'thread_panes_test.dart' show settleController;
import 'workspace_controller_test.dart' show WorkspaceTestBackend;
import 'support/generic_platform.dart';

class _UserQuit extends QuitPresentation {
  VoidCallback? _onReopen;
  @override
  void attach(VoidCallback onReopen) => _onReopen = onReopen;
  @override
  void dispose() => _onReopen = null;
  @override
  Future<bool> isUserInitiated() async => true;
  void reopen() => _onReopen!();
}

class _Backend extends WorkspaceTestBackend implements ProcessExitBackend {
  Completer<void>? writeGate, prepareGate;
  int commits = 0;
  @override
  Future<void> saveWorkspace(WorkspaceSnapshot value) async {
    await writeGate?.future;
    await super.saveWorkspace(value);
  }

  @override
  Future<void> prepareProcessExit() async {
    await prepareGate?.future;
  }

  @override
  Future<void> cancelProcessExit() async {}
  @override
  void commitProcessExit() => commits++;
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
  for (final edit in [false, true]) {
    test(
      'late ${edit ? 'edit' : 'reply'} acknowledgement preserves the frozen composition',
      () async {
        final backend = PersistentActions()..gate = Completer<void>();
        final controller = ChatController(backend)..start();
        controller.saveDraft(firstRoom.id, 'Ordinary draft');
        if (edit) {
          controller.beginEdit(firstRoom.id, actionMessage('target'));
        } else {
          controller.beginReply(firstRoom.id, actionMessage('target'));
        }
        controller.saveComposerText(firstRoom.id, 'Pending composition');
        final sending = controller.submitMessage(
          firstRoom.id,
          'Pending composition',
        );
        await controller
            .prepareWorkspaceShutdown(waitForSends: false)
            .timeout(const Duration(milliseconds: 300));
        expect(backend.gate!.isCompleted, isFalse);
        await controller.flushLocalStateChecked();
        backend.gate!.complete();
        await sending;
        expect(controller.composerTextFor(firstRoom.id), 'Pending composition');
        expect(controller.compositionFor(firstRoom.id)?.target.id, 'target');
        await controller.dispose();
        final restoredBackend = PersistentActions(
          WorkspaceSnapshot.fromJson(backend.saved!.toJson()),
        );
        final restored = ChatController(restoredBackend);
        expect(restored.composerTextFor(firstRoom.id), 'Pending composition');
        expect(restored.compositionFor(firstRoom.id), isNotNull);
        expect(restoredBackend.calls, isEmpty);
        if (edit) expect(restored.draftFor(firstRoom.id), 'Ordinary draft');
        await restored.dispose();
      },
    );
  }

  genericTestWidgets(
    'user quit exits with a pending send and preserves its draft',
    (tester) async {
      final backend = _Backend()..sendGate = Completer<void>();
      await tester.pumpWidget(
        BloatApp(initialBackend: backend, quitPresentation: _UserQuit()),
      );
      await tester.pumpAndSettle();
      final controller = tester
          .widget<DesktopShell>(find.byType(DesktopShell))
          .controller;
      controller.saveDraft(firstRoom.id, 'Still being submitted');
      final sending = controller.sendText(
        firstRoom.id,
        'Still being submitted',
      );
      try {
        await tester.runAsync(() async {
          expect(
            await _exit(tester).timeout(const Duration(milliseconds: 300)),
            {'response': 'exit'},
          );
        });
        expect(backend.sendGate!.isCompleted, isFalse);
        expect(backend.commits, 1);
        expect(backend.saved!.drafts[firstRoom.id], 'Still being submitted');
      } finally {
        await tester.pumpWidget(const SizedBox());
        backend.sendGate!.complete();
        await settleController(tester, sending);
        await tester.pumpAndSettle();
      }
      expect(backend.saved!.drafts[firstRoom.id], 'Still being submitted');
      expect(tester.takeException(), isNull);
    },
  );

  genericTestWidgets(
    'a send acknowledgement during final saving cannot erase the snapshot',
    (tester) async {
      final backend = _Backend()..sendGate = Completer<void>();
      await tester.pumpWidget(
        BloatApp(initialBackend: backend, quitPresentation: _UserQuit()),
      );
      await tester.pumpAndSettle();
      final controller = tester
          .widget<DesktopShell>(find.byType(DesktopShell))
          .controller;
      controller.saveDraft(firstRoom.id, 'Race with quit');
      final sending = controller.sendText(firstRoom.id, 'Race with quit');
      backend.writeGate = Completer<void>();
      final exit = _exit(tester);
      await tester.pump();
      expect(controller.acceptingSends, isFalse);
      backend.sendGate!.complete();
      await tester.pump();
      expect(controller.draftFor(firstRoom.id), 'Race with quit');
      backend.writeGate!.complete();
      await tester.pumpAndSettle();
      expect(await exit, {'response': 'exit'});
      expect(backend.saved!.drafts[firstRoom.id], 'Race with quit');
      await settleController(tester, sending);
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
    },
  );

  genericTestWidgets(
    'cancelled user quit resumes the pending send and editing',
    (tester) async {
      final backend = _Backend()
        ..prepareGate = Completer<void>()
        ..sendGate = Completer<void>();
      final presentation = _UserQuit();
      await tester.pumpWidget(
        BloatApp(initialBackend: backend, quitPresentation: presentation),
      );
      await tester.pumpAndSettle();
      final controller = tester
          .widget<DesktopShell>(find.byType(DesktopShell))
          .controller;
      controller.saveDraft(firstRoom.id, 'Continue after cancelled quit');
      final sending = controller.sendText(
        firstRoom.id,
        'Continue after cancelled quit',
      );
      final exit = _exit(tester);
      await tester.pump();
      expect(controller.acceptingSends, isFalse);
      expect(backend.sendGate!.isCompleted, isFalse);
      presentation.reopen();
      backend.prepareGate!.complete();
      await tester.pumpAndSettle();
      expect(await exit, {'response': 'cancel'});
      expect(backend.commits, 0);
      expect(find.text('Changes could not be saved'), findsNothing);
      expect(controller.acceptingSends, isTrue);
      backend.sendGate!.complete();
      await settleController(tester, sending);
      expect(controller.draftFor(firstRoom.id), isEmpty);
      expect(controller.saveDraft(firstRoom.id, 'New text'), isTrue);
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
    },
  );

  test('pre-deadline preparation skips side-pane sends and checks a local sign-out marker', () async {
    final backend = PaneBackend();
    final owner = ChatController(backend)..start();
    await owner.selectRoom(firstRoom);
    await owner.openThread(firstRoom, r'$root');
    final pane = owner.threadPanel.value!;
    final view = backend.views.single..sendGate = Completer<void>();
    final key = pane.timeline.value.draftKey;
    pane.saveDraft(key, 'Pending thread reply');
    final sending = pane.submitMessage(
      firstRoom.id,
      'Pending thread reply',
      draftKey: key,
      threadRootId: r'$root',
    );
    final marker = Completer<void>();
    final marking = owner.finishBeforeShutdown(() => marker.future);
    var finished = false;
    final quit = QuitCoordinator(
      controller: owner,
      waitForSends: false,
      onSaveFailure: (_) async => QuitDecision.keepOpen,
    );
    final exit = quit.run().then((value) {
      finished = true;
      return value;
    });
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(finished, isFalse);
    marker.complete();
    expect(await exit.timeout(const Duration(milliseconds: 300)), isTrue);
    expect(view.sendGate!.isCompleted, isFalse);
    expect(backend.saved!.drafts[key], 'Pending thread reply');
    view.sendGate!.complete();
    await sending;
    await marking;
    await quit.cleanup;
  });
}
