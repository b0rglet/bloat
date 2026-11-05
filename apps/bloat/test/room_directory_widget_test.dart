import 'dart:async';

import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/room_directory_backend.dart';
import 'package:bloat/core/room_management_backend.dart';
import 'package:bloat/features/composer/message_composer.dart';
import 'package:bloat/features/rooms/room_directory_dialog.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/app/loading_overlay.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'chat_controller_test.dart' show ControlledBackend, firstRoom;

class DirectoryFake extends ControlledBackend implements RoomDirectoryBackend {
  final lookups = <String>[];
  final pending = <String, Completer<RoomDirectory>>{};
  final sent = <String>[];
  final changes = <String>[];
  bool allowed = true;
  List<RoomPerson>? people;
  String? failure;
  Completer<void>? gate;
  RoomDirectory result(String name) => RoomDirectory(
    name: 'Room',
    topic: 'Topic',
    encrypted: true,
    canInvite: allowed,
    canSetName: allowed,
    canSetTopic: allowed,
    total: 2,
    matched: 2,
    members:
        people ??
        [
          RoomPerson(id: '@$name:test', name: name, membership: 'join'),
          const RoomPerson(
            id: '@tester:test',
            name: 'Self',
            membership: 'join',
          ),
        ],
  );
  @override
  Future<RoomDirectory> roomDirectory(
    String roomId, {
    String query = '',
  }) async {
    lookups.add(query);
    return pending[query]?.future ?? result(query.isEmpty ? 'Alice' : query);
  }

  @override
  Future<void> sendText(String roomId, String body) async {
    sent.add(body);
  }

  Future<void> change(String text) async {
    changes.add(text);
    await gate?.future;
    if (failure != null) throw ChatFailure(failure!);
  }

  @override
  Future<RoomChange> createPrivateRoom(String name, String topic) async {
    await change('create:$name:$topic');
    return const RoomChange(revision: 1, room: firstRoom);
  }

  @override
  Future<void> inviteRoomMember(String roomId, String user) =>
      change('invite:$user');
  @override
  Future<void> setRoomName(String roomId, String name) => change('name:$name');
  @override
  Future<void> setRoomTopic(String roomId, String topic) =>
      change('topic:$topic');
}

Future<void> frames(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 250));
  await tester.pump();
}

Future<void> open(WidgetTester tester, Widget child) async {
  tester.view.physicalSize = const Size(1100, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    BloatApplication(
      theme: bloatTheme(Brightness.dark),
      home: CupertinoPageScaffold(child: child),
    ),
  );
  await frames(tester);
}

void main() {
  testWidgets('Tab completes without sending; Enter then sends the full ID', (
    tester,
  ) async {
    final backend = DirectoryFake();
    final controller = ChatController(backend);
    await open(
      tester,
      MessageComposer(controller: controller, room: firstRoom),
    );
    final field = find.byKey(const ValueKey('message-input'));
    await tester.enterText(field, 'Hello @ali');
    await frames(tester);
    expect(find.byKey(const ValueKey('mention-@ali:test')), findsOneWidget);
    expect(find.byKey(const ValueKey('mention-@tester:test')), findsNothing);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await frames(tester);
    expect(backend.sent, isEmpty);
    expect(
      tester.widget<BloatTextField>(field).controller!.text,
      'Hello @ali:test ',
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await frames(tester);
    expect(backend.sent, ['Hello @ali:test ']);
    await tester.pumpWidget(const SizedBox());
    await tester.runAsync(controller.dispose);
  });
  testWidgets('arrows select a suggestion before Enter completes it', (
    tester,
  ) async {
    final backend = DirectoryFake()
      ..people = const [
        RoomPerson(id: '@alice:test', name: 'Alice', membership: 'join'),
        RoomPerson(id: '@bob:test', name: 'Bob', membership: 'join'),
      ];
    final controller = ChatController(backend);
    await open(
      tester,
      MessageComposer(controller: controller, room: firstRoom),
    );
    final field = find.byKey(const ValueKey('message-input'));
    await tester.enterText(field, '@');
    await frames(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await frames(tester);
    expect(tester.widget<BloatTextField>(field).controller!.text, '@bob:test ');
    expect(backend.sent, isEmpty);
    await tester.pumpWidget(const SizedBox());
    await tester.runAsync(controller.dispose);
  });
  testWidgets('pointer completion keeps focus and does not send', (
    tester,
  ) async {
    final backend = DirectoryFake();
    final controller = ChatController(backend);
    await open(
      tester,
      MessageComposer(controller: controller, room: firstRoom),
    );
    final field = find.byKey(const ValueKey('message-input'));
    await tester.enterText(field, '@ali');
    await frames(tester);
    await tester.tap(find.byKey(const ValueKey('mention-@ali:test')));
    await frames(tester);
    expect(tester.widget<BloatTextField>(field).controller!.text, '@ali:test ');
    expect(tester.widget<BloatTextField>(field).focusNode!.hasFocus, isTrue);
    expect(backend.sent, isEmpty);
    await tester.pumpWidget(const SizedBox());
    await tester.runAsync(controller.dispose);
  });
  testWidgets(
    'old lookups cannot replace newer results and Escape retains the draft',
    (tester) async {
      final backend = DirectoryFake();
      final controller = ChatController(backend);
      backend.pending['a'] = Completer();
      backend.pending['b'] = Completer();
      await open(
        tester,
        MessageComposer(controller: controller, room: firstRoom),
      );
      final field = find.byKey(const ValueKey('message-input'));
      await tester.enterText(field, '@a');
      await frames(tester);
      await tester.enterText(field, '@b');
      await frames(tester);
      backend.pending['b']!.complete(backend.result('Bob'));
      await frames(tester);
      backend.pending['a']!.complete(backend.result('Alice'));
      await frames(tester);
      expect(find.text('Bob'), findsOneWidget);
      expect(find.text('Alice'), findsNothing);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await frames(tester);
      expect(find.byKey(const ValueKey('mention-suggestions')), findsNothing);
      expect(controller.draftFor(firstRoom.id), '@b');
      await tester.pumpWidget(const SizedBox());
      await tester.runAsync(controller.dispose);
    },
  );
  testWidgets(
    'room permissions disable mutation controls and preserve member IDs',
    (tester) async {
      final backend = DirectoryFake()..allowed = false;
      await open(
        tester,
        RoomDirectoryDialog(backend: backend, room: firstRoom),
      );
      expect(find.text('@Alice:test'), findsOneWidget);
      expect(find.byKey(const ValueKey('invite-member-submit')), findsNothing);
      expect(find.byKey(const ValueKey('save-room-name')), findsNothing);
      expect(
        tester
            .widget<BloatTextField>(find.byKey(const ValueKey('room-name')))
            .readOnly,
        isTrue,
      );
      expect(backend.changes, isEmpty);
    },
  );
  testWidgets('failed invite keeps its input and blocks duplicate requests', (
    tester,
  ) async {
    final backend = DirectoryFake()
      ..failure = 'Permission changed'
      ..gate = Completer();
    await open(tester, RoomDirectoryDialog(backend: backend, room: firstRoom));
    final field = find.byKey(const ValueKey('invite-member'));
    await tester.ensureVisible(field);
    await tester.enterText(field, '@new:test');
    await frames(tester);
    final beforeLoading = tester.getRect(field);
    await tester.tap(find.byKey(const ValueKey('invite-member-submit')));
    await frames(tester);
    expect(backend.changes, ['invite:@new:test']);
    expect(
      tester.getRect(field),
      beforeLoading,
      reason: 'A loading indicator must not move the form',
    );
    expect(
      tester.getCenter(find.byType(BloatActivityIndicator)),
      tester.getCenter(find.byType(BloatLoadingOverlay)),
    );
    backend.gate!.complete();
    await frames(tester);
    expect(find.text('Permission changed'), findsOneWidget);
    expect(tester.widget<BloatTextField>(field).controller!.text, '@new:test');
    expect(tester.takeException(), isNull);
  });
  testWidgets('create failure retains name and topic', (tester) async {
    final backend = DirectoryFake()..failure = 'Offline';
    final controller = ChatController(backend);
    await open(tester, CreateRoomDialog(controller: controller));
    await tester.enterText(
      find.byKey(const ValueKey('create-room-name')),
      'Study',
    );
    await tester.enterText(
      find.byKey(const ValueKey('create-room-topic')),
      'Notes',
    );
    await tester.tap(find.byKey(const ValueKey('create-room-submit')));
    await frames(tester);
    expect(find.text('Offline'), findsOneWidget);
    expect(find.text('Study'), findsOneWidget);
    expect(backend.changes, ['create:Study:Notes']);
    await tester.pumpWidget(const SizedBox());
    await tester.runAsync(controller.dispose);
  });
}
