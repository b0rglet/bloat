import 'dart:async';
import 'dart:io';

import 'package:bloat/app/bloat_app.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/composition_draft.dart';
import 'package:bloat/core/message_actions_backend.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/native_backend.dart';
import 'package:bloat/core/native_model_adapters.dart' show mapCoreErrors;
import 'package:bloat/core/read_state.dart';
import 'package:bloat/core/workspace.dart';
import 'package:bloat/features/timeline/irc_message_row.dart';
import 'package:bloat/platform/workspace_store.dart';
import 'package:bloat/platform/session_vault.dart';
import 'package:bloat_matrix/bloat_matrix.dart' as matrix;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'chat_controller_test.dart' show firstRoom;

import 'package:bloat/app/desktop_shell.dart';

import 'concurrent_threads_test.dart' show PaneBackend;
import 'workspace_controller_test.dart' show WorkspaceTestBackend;
import 'support/glass_finders.dart';
import 'support/generic_platform.dart';

class UnusedVault extends SessionVault {
  @override
  Future<void> checkAvailable() async {}
  @override
  Future<void> write(StoredAccount account) =>
      throw StateError('A failed login must not save credentials.');
}

class StoredBackend extends WorkspaceTestBackend {
  StoredBackend(this.store);
  final WorkspaceStore store;
  bool fail = false;
  @override
  Future<void> saveWorkspace(WorkspaceSnapshot value) async {
    if (fail) throw const ChatFailure('Storage is unavailable.');
    await store.write(value);
  }
}

class QuitBackend extends WorkspaceTestBackend {
  bool fail = true;
  @override
  Future<void> saveWorkspace(WorkspaceSnapshot value) async {
    if (fail) throw const ChatFailure('Storage is unavailable.');
    await super.saveWorkspace(value);
  }
}

class RoomsErrorBackend extends WorkspaceTestBackend {
  RoomsErrorBackend(this.error);
  final ChatFailure error;
  @override
  Stream<RoomListUpdate> watchRooms() => Stream.error(error);
}

class RejectingBackend extends PaneBackend {
  bool rejectClose = false, rejectShutdown = false;
  int shutdownAttempts = 0;
  @override
  Future<void> closeTimeline(int id) async {
    if (rejectClose) throw const ChatFailure('Rejected close');
    await super.closeTimeline(id);
  }

  @override
  Future<void> shutdown() async {
    shutdownAttempts++;
    if (rejectShutdown) throw const ChatFailure('Rejected shutdown');
    await super.shutdown();
  }

  @override
  Future<RejectingBackend> createTimelineView() async {
    final view = RejectingBackend();
    views.add(view);
    return view;
  }
}

void main() {
  useGenericPlatform();
  test(
    'a real native sign-in failure leaves no uncommitted account directory',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'bloat-rejected-login-',
      );
      try {
        await expectLater(
          NativeBackend.login(
            homeserver: 'http://127.0.0.1:1',
            username: 'fixture',
            password: 'disposable-fixture-value',
            vault: UnusedVault(),
            storageRoot: root.path,
          ),
          throwsA(
            isA<ChatFailure>()
                .having((error) => error.kind, 'kind', ChatFailureKind.network)
                .having((error) => error.retryable, 'retryable', isTrue),
          ),
        );
        final accounts = Directory('${root.path}/accounts');
        if (Platform.isWindows) {
          // A store Windows still holds open is removed in the background,
          // retried after 1, 2, 4 and 8 seconds, so that the sharing
          // violation cannot stall or replace the sign-in error.
          final waited = Stopwatch()..start();
          while ((await accounts.list().toList()).isNotEmpty &&
              waited.elapsed < const Duration(seconds: 20)) {
            await Future<void>.delayed(const Duration(milliseconds: 100));
          }
        }
        expect(await accounts.list().toList(), isEmpty);
      } finally {
        await root.delete(recursive: true);
      }
    },
    timeout: Platform.isWindows ? const Timeout(Duration(minutes: 1)) : null,
  );

  test('accepted large workspace reopens and an excessive draft cannot poison unrelated saves', () async {
    final directory = await Directory.systemTemp.createTemp(
      'bloat-remediation-',
    );
    final store = WorkspaceStore(
      file: File('${directory.path}/workspace.enc'),
      accountId: 'review',
      storeSecret: 'ab' * 32,
    );
    final backend = StoredBackend(store);
    final controller = ChatController(backend);
    try {
      expect(controller.saveDraft('!first:test', 'x' * 32001), isTrue);
      for (var n = 0; n < 101; n++) {
        expect(controller.saveDraft('!room$n:test', 'draft'), isTrue);
      }
      expect(
        controller.saveDraft('!first:test', 'x' * (maxDraftBytes + 1)),
        isFalse,
      );
      controller.saveDraft('!other:test', 'still persisted');
      await controller.flushLocalStateChecked();
      final saved = await store.read();
      expect(saved.drafts['!first:test']!.length, 32001);
      expect(saved.drafts['!other:test'], 'still persisted');
      final large = WorkspaceSnapshot(
        drafts: {
          for (var n = 0; n < 100; n++) '!draft$n:test': 'line\n' * 1000,
        },
        compositions: {
          for (var n = 0; n < 16; n++)
            '!draft$n:test': CompositionDraft(
              kind: CompositionKind.edit,
              targetId: 'row$n',
              senderId: '@user:test',
              senderName: 'User',
              preview: 'Preview',
              text: 'e' * 31900,
            ),
        },
        readProgress: {
          for (var n = 0; n < 40; n++)
            '!room$n:test': RoomReadProgress(
              viewed: [
                for (var m = 0; m < 1000; m++)
                  '\$event-${n.toString().padLeft(2, '0')}${m.toString().padLeft(4, '0')}${'e' * 36}',
              ],
            ),
        },
      );
      await store.write(large);
      expect(await store.file.length(), greaterThan(4 * 1024 * 1024));
      expect((await store.read()).drafts, large.drafts);
    } finally {
      await controller.dispose();
      await directory.delete(recursive: true);
    }
  });

  test(
    'rejected native close ends loading and the same room can be retried',
    () async {
      final backend = RejectingBackend()..rejectClose = true;
      final controller = ChatController(backend);
      await controller.selectRoom(firstRoom);
      expect(controller.timeline.value.loading, isFalse);
      expect(controller.timeline.value.error, 'Rejected close');
      backend.rejectClose = false;
      await controller.selectRoom(firstRoom);
      expect(
        backend.timelines.containsKey(controller.timelineGeneration),
        isTrue,
      );
      await controller.dispose();
    },
  );

  test('rejected pane cleanup still attempts shutdown and cannot poison the next pane', () async {
    final backend = RejectingBackend();
    final controller = ChatController(backend);
    await controller.selectRoom(firstRoom);
    await controller.openThread(firstRoom, r'$one');
    final view = backend.views.single as RejectingBackend;
    view
      ..rejectClose = true
      ..rejectShutdown = true;
    await controller.closeThread();
    expect(view.shutdownAttempts, 1);
    expect(view.timelines.values.every((s) => !s.hasListener), isTrue);
    expect(controller.threadWarning.value, isNotNull);
    await controller.openThread(firstRoom, r'$two');
    expect(controller.threadPanel.value!.timeline.value.threadRootId, r'$two');
    await controller.dispose();
  });

  test('a rejected root shutdown releases stream subscriptions before reporting failure', () async {
    final backend = RejectingBackend()..rejectShutdown = true;
    final controller = ChatController(backend);
    await controller.selectRoom(firstRoom);
    await expectLater(controller.dispose(), throwsA(isA<ChatFailure>()));
    expect(backend.timelines.values.every((s) => !s.hasListener), isTrue);
    expect(backend.shutdownAttempts, 1);
  });

  test(
    'room sync handles authentication, network and nonrecoverable errors',
    () async {
      for (final (kind, status, warning) in [
        (ChatFailureKind.sessionExpired, ConnectionStatus.reconnecting, null),
        (ChatFailureKind.authentication, ConnectionStatus.reconnecting, null),
        (ChatFailureKind.network, ConnectionStatus.reconnecting, 'Failure'),
        (ChatFailureKind.closed, ConnectionStatus.stopped, 'Failure'),
        (ChatFailureKind.storage, ConnectionStatus.stopped, 'Failure'),
      ]) {
        final controller = ChatController(
          RoomsErrorBackend(ChatFailure('Failure', kind: kind)),
        )..start();
        await Future<void>.delayed(Duration.zero);
        expect(controller.connection.value, status);
        expect(controller.readWarning.value, warning);
        await controller.dispose();
      }
    },
  );

  test(
    'draft admission counts UTF-8 bytes and refuses a new slot before mutation',
    () async {
      final controller = ChatController(WorkspaceTestBackend());
      expect(
        controller.saveDraft('unicode', '😀' * (maxDraftBytes ~/ 4)),
        isTrue,
      );
      expect(
        controller.saveDraft('unicode', '😀' * (maxDraftBytes ~/ 4 + 1)),
        isFalse,
      );
      for (var i = 1; i < maxDrafts; i++) {
        expect(controller.saveDraft('room$i', 'draft'), isTrue);
      }
      expect(controller.saveDraft('one-too-many', 'draft'), isFalse);
      expect(controller.draftFor('one-too-many'), isEmpty);
      expect(controller.saveDraft('room1', 'updated'), isTrue);
      await controller.dispose();
    },
  );

  test('native error categories survive lazy stream mapping', () async {
    final error =
        await mapCoreErrors(
          Stream<int>.error(
            const matrix.CoreError(
              kind: matrix.CoreErrorKind.sessionExpired,
              message: 'Expired',
              retryable: false,
            ),
          ),
        ).first.catchError((Object error) {
          expect(
            error,
            isA<ChatFailure>().having(
              (e) => e.kind,
              'kind',
              ChatFailureKind.sessionExpired,
            ),
          );
          return -1;
        });
    expect(error, -1);
  });

  genericTestWidgets(
    'hostile timestamps and authenticity failures remain visible per message',
    (tester) async {
      expect(isKnownMatrixTimestamp(9007199254740991), isFalse);
      expect(isKnownMatrixTimestamp(8640000000000000), isTrue);
      await tester.pumpWidget(
        BloatApplication(
          home: Center(
            child: SizedBox(
              width: 700,
              child: MessageRow(
                message: ChatMessage(
                  id: 'hostile',
                  senderId: '@other:test',
                  senderName: 'Alice (@other:test)',
                  body: 'Body survives',
                  timestamp: matrixTimestamp(9007199254740991),
                  timestampKnown: false,
                  authenticity: MessageAuthenticity.sentInClear,
                ),
                usernameColumnWidth: 144,
              ),
            ),
          ),
        ),
      );
      expect(find.text('Body survives'), findsOneWidget);
      expect(find.text('--:--'), findsOneWidget);
      expect(find.text('@other:test'), findsOneWidget);
      expect(
        find.text('Unencrypted message in an encrypted conversation'),
        findsNothing,
      );
      expect(
        findGlassTooltip('Unencrypted message in an encrypted conversation'),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    },
  );

  genericTestWidgets(
    'failed persistence cancels quit until an explicit choice',
    (tester) async {
      final backend = QuitBackend();
      await tester.pumpWidget(BloatApp(initialBackend: backend));
      await tester.pumpAndSettle();
      final shell = tester.widget<DesktopShell>(find.byType(DesktopShell));
      shell.controller.saveDraft(firstRoom.id, 'unsaved');
      final request = tester.binding.defaultBinaryMessenger
          .handlePlatformMessage(
            'flutter/platform',
            const JSONMethodCodec().encodeMethodCall(
              const MethodCall('System.requestAppExit'),
            ),
            (_) {},
          );
      await tester.pumpAndSettle();
      expect(find.text('Changes could not be saved'), findsOneWidget);
      await tester.tap(find.text('Keep open'));
      await tester.pumpAndSettle();
      await request;
      expect(shell.controller.draftFor(firstRoom.id), 'unsaved');
      backend.fail = false;
      await shell.controller.flushLocalStateChecked();
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
    },
  );
}
