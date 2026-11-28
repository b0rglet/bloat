import 'dart:async';
import 'dart:io';

import 'package:bloat/app/bloat_app.dart';
import 'package:bloat/app/desktop_shell.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/account_backend.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/read_state.dart';
import 'package:bloat/core/room_management_backend.dart';
import 'package:bloat/core/workspace.dart';
import 'package:bloat/platform/workspace_store.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'chat_controller_test.dart' show firstRoom;
import 'concurrent_threads_test.dart' show PaneBackend;
import 'thread_panes_test.dart' show settleController;
import 'workspace_controller_test.dart' show WorkspaceTestBackend;
import 'support/generic_platform.dart';

class _Backend extends WorkspaceTestBackend
    implements CheckedShutdownBackend, ReadStateBackend {
  _Backend([super.initialWorkspace = const WorkspaceSnapshot()]);
  WorkspaceStore? store;
  final committing = Completer<void>();
  Completer<void>? commitGate, readGate;
  int commits = 0, reads = 0;
  @override
  Future<void> prepareShutdownChecked() async {}
  @override
  Future<void> cancelShutdown() async {}
  @override
  Future<void> commitShutdown() async {
    commits++;
    if (!committing.isCompleted) committing.complete();
    await commitGate?.future;
  }

  @override
  Future<void> saveWorkspace(WorkspaceSnapshot value) async {
    await store?.write(value);
    await super.saveWorkspace(value);
  }

  @override
  Future<RoomChange> advanceReadState(
    String room,
    String seen,
    String? fully,
    bool share,
  ) async {
    reads++;
    await readGate?.future;
    return const RoomChange(revision: 1);
  }

  @override
  Future<RoomChange> setRoomUnread(String room, bool unread) async =>
      const RoomChange(revision: 1);
}

class _QueuedRoomsBackend extends WorkspaceTestBackend {
  _QueuedRoomsBackend() {
    updates = StreamController<RoomListUpdate>(
      onPause: () => pauses++,
      onResume: () => resumes++,
    );
  }
  late final StreamController<RoomListUpdate> updates;
  int watches = 0, pauses = 0, resumes = 0;
  @override
  Stream<RoomListUpdate> watchRooms() {
    watches++;
    return updates.stream;
  }
}

Future<void> _exit(WidgetTester tester, List<Object?> responses) =>
    tester.binding.defaultBinaryMessenger.handlePlatformMessage(
      'flutter/platform',
      const JSONMethodCodec().encodeMethodCall(
        const MethodCall('System.requestAppExit'),
      ),
      (data) => responses.add(
        data == null ? null : const JSONMethodCodec().decodeEnvelope(data),
      ),
    );

Future<void> _settleIo(WidgetTester tester, Future<void> operation) async {
  var done = false;
  Object? error;
  operation.then(
    (_) => done = true,
    onError: (Object value) {
      error = value;
      done = true;
    },
  );
  for (var i = 0; i < 200 && !done; i++) {
    await tester.pump(const Duration(milliseconds: 10));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 5)),
    );
  }
  expect(error, isNull);
  expect(done, isTrue);
  await operation;
}

Future<ChatController> _attach(WidgetTester tester, _Backend backend) async {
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
  return controller;
}

void main() {
  useGenericPlatform();
  test(
    'room subscription started during shutdown pauses and resumes once',
    () async {
      final backend = _QueuedRoomsBackend();
      final controller = ChatController(backend);
      addTearDown(() async {
        await controller.dispose();
        await backend.updates.close();
      });
      var deliveries = 0;
      controller.rooms.addListener(() => deliveries++);
      await controller.prepareWorkspaceShutdown();
      controller.start();
      controller.start();
      expect(backend.watches, 1);
      expect(backend.pauses, 1);
      backend.updates.add(
        const RoomListUpdate(
          rooms: [firstRoom],
          status: ConnectionStatus.online,
          sequence: 0,
        ),
      );
      await Future<void>.delayed(Duration.zero);
      expect(controller.rooms.value, isEmpty);
      expect(deliveries, 0);
      expect(backend.resumes, 0);

      controller.cancelWorkspaceShutdown();
      await Future<void>.delayed(Duration.zero);
      expect(controller.rooms.value.map((room) => room.id), [firstRoom.id]);
      expect(deliveries, 1);
      expect(backend.resumes, 1);
      controller.cancelWorkspaceShutdown();
      await Future<void>.delayed(Duration.zero);
      expect(deliveries, 1);
      expect(backend.resumes, 1);
    },
  );

  test('account shutdown drains a side-pane send and cancellation resumes both streams', () async {
    final backend = PaneBackend();
    final owner = ChatController(backend)..start();
    await owner.selectRoom(firstRoom);
    await owner.openThread(firstRoom, r'$root');
    final pane = owner.threadPanel.value!;
    final view = backend.views.single..sendGate = Completer<void>();
    final key = pane.timeline.value.draftKey;
    pane.saveDraft(key, 'side reply');
    final sending = pane.submitMessage(
      firstRoom.id,
      'side reply',
      draftKey: key,
      threadRootId: r'$root',
    );
    var ready = false;
    final preparing = owner.prepareWorkspaceShutdown().then(
      (_) => ready = true,
    );
    await Future<void>.delayed(Duration.zero);
    expect(ready, isFalse);
    view.sendGate!.complete();
    await sending;
    await preparing;
    owner.freezeWorkspaceForShutdown();
    await owner.flushLocalStateChecked();
    expect(backend.saved!.drafts[key], isNull);
    expect(pane.saveDraft(key, 'after freeze'), isFalse);
    backend.timelines[owner.timelineGeneration]!.addError(
      const ChatFailure('main resumed'),
    );
    view.timelines[pane.timelineGeneration]!.addError(
      const ChatFailure('side resumed'),
    );
    await Future<void>.delayed(Duration.zero);
    expect(owner.timeline.value.error, isNull);
    expect(pane.timeline.value.error, isNull);
    owner.cancelWorkspaceShutdown();
    await Future<void>.delayed(Duration.zero);
    expect(owner.timeline.value.error, 'main resumed');
    expect(pane.timeline.value.error, 'side resumed');
    expect(pane.saveDraft(key, 'usable again'), isTrue);
    await owner.dispose();
  });

  genericTestWidgets(
    'pending send settles before commit; failed encrypted draft cleanup keeps quit retryable',
    (tester) async {
      final root = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('bloat-quit-workspace-'),
      ))!;
      final store = WorkspaceStore(
        file: File('${root.path}/workspace'),
        accountId: 'a' * 32,
        storeSecret: 'b' * 64,
      );
      final backend = _Backend()
        ..store = store
        ..sendGate = Completer<void>();
      final controller = await _attach(tester, backend);
      controller.saveDraft(firstRoom.id, 'queued once');
      await _settleIo(tester, controller.flushLocalStateChecked());
      final sending = controller.sendText(firstRoom.id, 'queued once');
      final responses = <Object?>[];
      final exiting = _exit(tester, responses);
      // Account-owned pending intake animates the composer while the send gate
      // is held, so there are intentionally no settled animation frames yet.
      await tester.pump();
      expect(controller.pendingSubmissions.value, contains(firstRoom.id));
      expect(responses, isEmpty);
      expect(backend.commits, 0);
      expect(controller.preparingShutdown, isTrue);
      await tester.runAsync(
        () => Directory('${store.file.path}.pending').create(),
      );
      backend.sendGate!.complete();
      await _settleIo(tester, sending);
      // The encrypted store uses real file I/O, which fake-clock settling
      // alone cannot drain. Wait for the quit path to observe that failure.
      for (
        var i = 0;
        i < 300 && find.text('Changes could not be saved').evaluate().isEmpty;
        i++
      ) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)),
        );
        await tester.pump(const Duration(milliseconds: 10));
      }
      await tester.pumpAndSettle();
      expect(find.text('Changes could not be saved'), findsOneWidget);
      expect(backend.commits, 0);
      expect(controller.draftFor(firstRoom.id), isEmpty);
      final unchanged = await tester.runAsync(store.read);
      expect(unchanged!.drafts[firstRoom.id], 'queued once');
      await tester.tap(find.text('Keep open'));
      await _settleIo(tester, exiting);
      expect(responses.single, {'response': 'cancel'});
      expect(controller.preparingShutdown, isFalse);
      await tester.runAsync(
        () => Directory('${store.file.path}.pending').delete(),
      );
      await _settleIo(tester, controller.flushLocalStateChecked());
      final recovered = await tester.runAsync(store.read);
      expect(recovered!.drafts[firstRoom.id], isNull);
      final retryResponses = <Object?>[];
      await _settleIo(tester, _exit(tester, retryResponses));
      expect(retryResponses.single, {'response': 'exit'});
      expect(backend.commits, 1);
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
      await tester.runAsync(() => root.delete(recursive: true));
    },
  );

  genericTestWidgets(
    'read acknowledgement during commit cannot create a new unsaved workspace mutation',
    (tester) async {
      final backend =
          _Backend(
              const WorkspaceSnapshot(
                readProgress: {
                  '!first:test': RoomReadProgress(
                    seen: r'$seen',
                    fullyRead: r'$seen',
                    pending: true,
                  ),
                },
              ),
            )
            ..readGate = Completer<void>()
            ..commitGate = Completer<void>();
      final controller = await _attach(tester, backend);
      controller.saveDraft(firstRoom.id, 'preserved');
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump();
      expect(backend.reads, 1);
      final responses = <Object?>[];
      final exiting = _exit(tester, responses);
      await tester.pumpAndSettle();
      expect(backend.commits, 1);
      backend.readGate!.complete();
      await tester.pumpAndSettle();
      expect(controller.reads.progress[firstRoom.id]!.pending, isTrue);
      expect(backend.saved!.readProgress[firstRoom.id]!.pending, isTrue);
      expect(controller.saveDraft(firstRoom.id, 'late write'), isFalse);
      expect(controller.draftFor(firstRoom.id), 'preserved');
      backend.commitGate!.complete();
      await settleController(tester, exiting);
      expect(responses.single, {'response': 'exit'});
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
    },
  );

  test(
    'failed writer close retains pending data for retry or explicit discard',
    () async {
      var fail = true;
      WorkspaceSnapshot? saved;
      final writer = WorkspaceWriter((value) async {
        if (fail) throw StateError('storage unavailable');
        saved = value;
      });
      writer.update(const WorkspaceSnapshot(drafts: {'room': 'keep'}));
      await expectLater(writer.close(), throwsA(isA<ChatFailure>()));
      expect(writer.warning.value, isNotNull);
      fail = false;
      await writer.close();
      expect(saved!.drafts['room'], 'keep');
      final discarded = WorkspaceWriter(
        (_) async => throw StateError('storage unavailable'),
      );
      discarded.update(
        const WorkspaceSnapshot(drafts: {'room': 'discard explicitly'}),
      );
      await discarded.close(discard: true);
    },
  );
}
