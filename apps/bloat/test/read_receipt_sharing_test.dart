import 'dart:async';

import 'package:bloat/core/chat_backend.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/read_coordinator.dart';
import 'package:bloat/core/read_state.dart';
import 'package:bloat/core/room_management_backend.dart';
import 'package:bloat/core/thread_backend.dart';
import 'package:bloat/core/workspace.dart';
import 'package:bloat/platform/desktop_services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'notification_coordinator_test.dart' show TestDesktop;
import 'thread_read_coordinator_test.dart' show ThreadReadsFixture;

const _room = '!room:test';
const _root = r'$root';
const _seen = r'$seen';

class _HeldBackend extends ThreadReadsFixture
    implements ConcurrentTimelineBackend {
  _HeldBackend({required super.initialWorkspace}) {
    offline = false;
  }

  final view = ThreadReadsFixture()..offline = false;
  Completer<void>? saveGate, reminderGate;
  bool saving = false, settingReminder = false;

  @override
  Future<void> saveWorkspace(WorkspaceSnapshot value) async {
    saving = true;
    await saveGate?.future;
    await super.saveWorkspace(value);
  }

  @override
  Future<RoomChange> setRoomUnread(String roomId, bool unread) async {
    settingReminder = true;
    await reminderGate?.future;
    return super.setRoomUnread(roomId, unread);
  }

  @override
  Future<ChatBackend> createTimelineView() async => view;

  @override
  Future<void> markThreadRead(
    String roomId,
    String root,
    String event,
    bool public,
  ) async {
    threadCalls.add((roomId, root, event, public));
    await gate?.future;
  }
}

class _Fixture {
  _Fixture({required this.thread, bool shared = false, bool reminder = false}) {
    backend = _HeldBackend(
      initialWorkspace: WorkspaceSnapshot(
        shareReadReceipts: shared,
        readProgress: thread
            ? const {}
            : {
                _room: RoomReadProgress(
                  seen: _seen,
                  fullyRead: _seen,
                  pending: true,
                  reminder: reminder ? false : null,
                  reminderPending: reminder,
                ),
              },
        threadReads: thread
            ? {key: const ThreadReadPosition(_room, _root, _seen)}
            : const {},
      ),
    );
    controller = ChatController(backend)..start();
    controller.connection.value = ConnectionStatus.online;
    coordinator = ReadCoordinator(controller, desktop: desktop);
  }

  final bool thread;
  final desktop = TestDesktop()
    ..current = const DesktopStatus(permission: 'denied', focused: false);
  late final _HeldBackend backend;
  late final ChatController controller;
  late final ReadCoordinator coordinator;

  String get key => conversationKey(_room, _root);
  bool get pending => thread
      ? controller.threadReads.value.containsKey(key)
      : controller.reads.forRoom(_room)!.pending;
  List<(String, String?, String?, bool)> get requests => thread
      ? backend.threadCalls
      : backend.calls.where((call) => call.$2 != null).toList();

  Future<void> start(WidgetTester tester) async {
    backend.gate = Completer<void>();
    await coordinator.start();
    await tester.pump(const Duration(milliseconds: 200));
    expect(requests, hasLength(1));
    expect(pending, isTrue);
  }

  Future<void> complete(WidgetTester tester) async {
    backend.gate!.complete();
    await tester.pump();
  }

  Future<void> dispose() async {
    await coordinator.dispose();
    await controller.dispose();
    await backend.roomStream.close();
    await backend.view.roomStream.close();
    await desktop.eventStream.close();
  }
}

void main() {
  for (final thread in [false, true]) {
    final scope = thread ? 'thread' : 'room';
    for (final (description, initial, changes, resend) in [
      ('enable public sharing', false, [true], true),
      ('disable public sharing', true, [false], true),
      ('retain a newer return to private sharing', false, [true, false], true),
      (
        'retain the latest of repeated toggles',
        false,
        [true, false, true],
        true,
      ),
      ('acknowledge unchanged private sharing', false, <bool>[], false),
      ('acknowledge unchanged public sharing', true, <bool>[], false),
      ('ignore an unchanged private preference', false, [false], false),
      ('ignore an unchanged public preference', true, [true], false),
    ]) {
      testWidgets('$scope receipts $description during an in-flight request', (
        tester,
      ) async {
        final fixture = (await tester.runAsync(
          () async => _Fixture(thread: thread, shared: initial),
        ))!;
        addTearDown(() => tester.runAsync(fixture.dispose));
        await fixture.start(tester);
        expect(fixture.requests.single.$4, initial);
        final submitted = fixture.controller.reads.forRoom(_room);
        for (final value in changes) {
          fixture.controller.setPublicReadReceipts(value);
        }
        if (!thread) {
          // The reproduction must not advance visibility or replace progress.
          expect(fixture.controller.reads.forRoom(_room), same(submitted));
        }
        await fixture.complete(tester);
        expect(fixture.pending, resend);
        await fixture.controller.flushLocalState();
        expect(
          thread
              ? fixture.backend.saved!.threadReads.containsKey(fixture.key)
              : fixture.backend.saved!.readProgress[_room]!.pending,
          resend,
        );

        if (resend) {
          fixture.backend.gate = Completer<void>();
          await tester.pump(const Duration(milliseconds: 200));
          expect(fixture.requests, hasLength(2));
          expect(fixture.requests.last.$4, changes.last);
          expect(fixture.requests.last, (
            _room,
            thread ? _root : _seen,
            _seen,
            changes.last,
          ));
          expect(fixture.pending, isTrue);
          await fixture.complete(tester);
          expect(fixture.pending, isFalse);
        }
        await tester.pump(const Duration(seconds: 1));
        expect(fixture.requests, hasLength(resend ? 2 : 1));
      });
    }

    testWidgets(
      '$scope receipts stop after disposal with newer sharing pending',
      (tester) async {
        final fixture = (await tester.runAsync(
          () async => _Fixture(thread: thread),
        ))!;
        addTearDown(() => tester.runAsync(fixture.dispose));
        await fixture.start(tester);
        fixture.controller.setPublicReadReceipts(true);
        await tester.runAsync(fixture.coordinator.dispose);
        await fixture.complete(tester);
        await tester.pump(const Duration(seconds: 1));
        expect(fixture.pending, isTrue);
        expect(fixture.requests, hasLength(1));
      },
    );

    testWidgets(
      '$scope receipt uses the preference after a held workspace save',
      (tester) async {
        final fixture = (await tester.runAsync(
          () async => _Fixture(thread: thread),
        ))!;
        addTearDown(() => tester.runAsync(fixture.dispose));
        fixture.backend.gate = Completer<void>();
        fixture.backend.saveGate = Completer<void>();
        fixture.controller.setPublicReadReceipts(true);
        await fixture.coordinator.start();
        await tester.pump(const Duration(milliseconds: 200));
        expect(fixture.backend.saving, isTrue);
        expect(fixture.requests, isEmpty);
        fixture.controller.setPublicReadReceipts(false);
        fixture.backend.saveGate!.complete();
        await tester.pump();
        expect(fixture.requests, hasLength(1));
        expect(fixture.requests.single.$4, isFalse);
        await fixture.complete(tester);
        expect(fixture.pending, isFalse);
        await tester.pump(const Duration(seconds: 1));
        expect(fixture.requests, hasLength(1));
      },
    );
  }

  testWidgets(
    'room receipt uses the preference after a held reminder request',
    (tester) async {
      final fixture = (await tester.runAsync(
        () async => _Fixture(thread: false, reminder: true),
      ))!;
      addTearDown(() => tester.runAsync(fixture.dispose));
      fixture.backend.gate = Completer<void>();
      fixture.backend.reminderGate = Completer<void>();
      await fixture.coordinator.start();
      await tester.pump(const Duration(milliseconds: 200));
      expect(fixture.backend.settingReminder, isTrue);
      expect(fixture.requests, isEmpty);
      fixture.controller.setPublicReadReceipts(true);
      fixture.backend.reminderGate!.complete();
      await tester.pump();
      expect(fixture.requests, hasLength(1));
      expect(fixture.requests.single.$4, isTrue);
      await fixture.complete(tester);
      expect(fixture.pending, isFalse);
      expect(fixture.controller.reads.forRoom(_room)!.reminderPending, isFalse);
      await tester.pump(const Duration(seconds: 1));
      expect(fixture.requests, hasLength(1));
    },
  );

  testWidgets('successful reminder acknowledgement survives a sharing toggle', (
    tester,
  ) async {
    final fixture = (await tester.runAsync(
      () async => _Fixture(thread: false, reminder: true),
    ))!;
    addTearDown(() => tester.runAsync(fixture.dispose));
    await fixture.start(tester);
    expect(fixture.backend.calls, [
      (_room, null, null, false),
      (_room, _seen, _seen, false),
    ]);
    fixture.controller.setPublicReadReceipts(true);
    await fixture.complete(tester);
    expect(fixture.pending, isTrue);
    expect(fixture.controller.reads.forRoom(_room)!.reminderPending, isFalse);
    fixture.backend.gate = Completer<void>();
    await tester.pump(const Duration(milliseconds: 200));
    expect(fixture.backend.calls, hasLength(3));
    expect(fixture.backend.calls.last, (_room, _seen, _seen, true));
    await fixture.complete(tester);
    expect(fixture.pending, isFalse);
  });

  testWidgets(
    'a preference set through a pane retains the parent receipt work',
    (tester) async {
      final fixture = (await tester.runAsync(
        () async => _Fixture(thread: false),
      ))!;
      addTearDown(() => tester.runAsync(fixture.dispose));
      await fixture.start(tester);
      await tester.runAsync(
        () => fixture.controller.openThread(fixture.backend.current, _root),
      );
      final pane = fixture.controller.threadPanel.value!;
      pane.setPublicReadReceipts(true);
      expect(fixture.controller.shareReadReceipts.value, isTrue);
      await fixture.complete(tester);
      expect(fixture.pending, isTrue);
      fixture.backend.gate = Completer<void>();
      await tester.pump(const Duration(milliseconds: 200));
      expect(fixture.requests, hasLength(2));
      expect(fixture.requests.last.$4, isTrue);
      await fixture.complete(tester);
      expect(fixture.pending, isFalse);
      expect(fixture.backend.view.calls, isEmpty);
    },
  );
}
