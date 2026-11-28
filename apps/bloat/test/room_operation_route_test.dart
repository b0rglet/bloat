import 'dart:async';

import 'package:bloat/app/bloat_app.dart';
import 'package:bloat/app/desktop_shell.dart';
import 'package:bloat/app/glass_widgets.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/event_navigation_backend.dart';
import 'package:bloat/core/member_directory.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/features/timeline/irc_message_row.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/features/rooms/message_link_dialog.dart';
import 'package:bloat/core/room_directory_backend.dart';
import 'package:bloat/core/room_management_backend.dart';
import 'package:bloat/features/about/licenses_panel.dart';
import 'package:bloat/features/rooms/room_dialogs.dart';
import 'package:bloat/features/rooms/room_directory_dialog.dart';
import 'package:flutter_test/flutter_test.dart';

import 'room_directory_widget_test.dart' show DirectoryFake;
import 'support/multi_account_backend.dart';
import 'support/room_backend.dart' show directRoom;
import 'support/glass_finders.dart';
import 'support/generic_platform.dart';

class _Backend extends MultiAccountBackend implements RoomDirectoryBackend {
  _Backend(super.accountUser);
  final directory = DirectoryFake();
  Completer<MessageLocation>? linkGate;
  final links = <String>[];

  @override
  Future<MessageLocation> resolveMessageLink(String link) async {
    links.add(link);
    return linkGate?.future ??
        MessageLocation(roomId: sharedRoom.id, eventId: r'$destination');
  }

  @override
  Future<RoomChange> createPrivateRoom(String name, String topic) async {
    actions.add('create:$name');
    await actionGate?.future;
    joined = [...joined, directRoom];
    revision++;
    publish();
    return RoomChange(revision: revision, room: directRoom);
  }

  @override
  Future<RoomDirectory> roomDirectory(String roomId, {String query = ''}) =>
      directory.roomDirectory(roomId, query: query);
  @override
  Future<void> inviteRoomMember(String roomId, String user) =>
      directory.inviteRoomMember(roomId, user);
  @override
  Future<void> setRoomName(String roomId, String name) =>
      directory.setRoomName(roomId, name);
  @override
  Future<void> setRoomTopic(String roomId, String topic) =>
      directory.setRoomTopic(roomId, topic);
}

class _MentionBackend extends _Backend implements MemberDirectoryBackend {
  _MentionBackend() : super('@a:test');
  @override
  final members = MemberDirectory(
    loadProfile: (_, user) async =>
        (name: 'Alice Jones ($user)', avatarKey: null),
    loadThumbnail: (_, _, _) async => null,
  );
}

DesktopShell _shell(WidgetTester tester) =>
    tester.widget<DesktopShell>(find.byType(DesktopShell, skipOffstage: false));

void main() {
  useGenericPlatform();
  test('an unjoined federated event opens after confirmation with both via servers intact', () async {
    final backend = _Backend('@a:test');
    final controller = ChatController(backend)..start();
    addTearDown(controller.dispose);
    await Future<void>.delayed(Duration.zero);
    await controller.selectRoom(sharedRoom);
    backend.linkGate = Completer()
      ..complete(
        MessageLocation(roomId: directRoom.id, eventId: r'$destination'),
      );
    const link =
        r'https://matrix.to/#/!direct:test/$destination?via=remote.one&via=remote.two';
    await controller.openMessageLink(link, confirmJoin: (_, _) async => false);
    expect(backend.actions, isEmpty);
    expect(controller.selection.value?.id, sharedRoom.id);
    await controller.openMessageLink(
      link,
      confirmJoin: (target, _) async => target.roomId == directRoom.id,
    );
    expect(backend.actions, ['join:$link']);
    expect(backend.focused, [(directRoom.id, r'$destination')]);
    backend.linkGate = Completer()
      ..complete(MessageLocation(roomId: sharedRoom.id));
    await controller.openMessageLink('matrix:r/alias:elsewhere.test');
    expect(controller.selection.value?.id, sharedRoom.id);
    expect(controller.timeline.value.focusEventId, isNull);
    expect(backend.actions, hasLength(1));
  });

  genericTestWidgets(
    'a link can open another signed-in account’s room without joining twice',
    (tester) async {
      final source = _Backend('@here:one.test');
      final other = _Backend('@there:two.test')..joined = [directRoom];
      source.linkGate = Completer()
        ..complete(
          MessageLocation(roomId: directRoom.id, eventId: r'$destination'),
        );
      await tester.pumpWidget(BloatApp(initialBackends: [source, other]));
      await tester.pumpAndSettle();
      final original = _shell(tester).controller;
      final context = tester.element(find.byType(DesktopShell));
      final opening = openChatLink(
        context,
        original,
        r'https://matrix.to/#/!direct:test/$destination?via=two.test',
      );
      await tester.pumpAndSettle();
      expect(find.text(directRoom.id), findsOneWidget);
      expect(
        find.text(
          r'https://matrix.to/#/!direct:test/$destination?via=two.test',
        ),
        findsOneWidget,
      );
      await tester.tap(find.text('Open as @there:two.test'));
      await tester.pumpAndSettle();
      expect(await opening, isTrue);
      expect(_shell(tester).controller.backend, same(other));
      expect(other.focused, [(directRoom.id, r'$destination')]);
      expect(source.actions, isEmpty);
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
    },
  );

  genericTestWidgets(
    'opening a timeline mention displays the full user identity and offers a direct chat',
    (tester) async {
      final backend = _MentionBackend();
      final controller = ChatController(backend)..start();
      addTearDown(controller.dispose);
      await tester.pump();
      await controller.selectRoom(sharedRoom);
      await tester.pumpWidget(
        BloatApplication(
          home: Builder(
            builder: (context) => MessageRow(
              message: ChatMessage(
                id: 'm',
                senderId: '@a:test',
                senderName: 'Sender',
                body: 'Hello @alice:other.test!',
                timestamp: DateTime(2026),
              ),
              usernameColumnWidth: 80,
              roomId: sharedRoom.id,
              members: backend.members,
              onMessageLink: (link) =>
                  followTimelineLink(context, controller, link),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('@Alice Jones'));
      await tester.pumpAndSettle();
      expect(find.text('User profile'), findsOneWidget);
      expect(find.text('Alice Jones'), findsOneWidget);
      expect(find.text('@alice:other.test'), findsOneWidget);
      expect(backend.actions, isEmpty);
      await tester.tap(find.text('Message'));
      await tester.pumpAndSettle();
      expect(backend.actions, ['dm:@alice:other.test']);
      expect(backend.links, isEmpty);
    },
  );

  for (final action in ['create', 'join', 'dm']) {
    genericTestWidgets(
      '$action completion closes its own route beneath About',
      (tester) async {
        tester.view.physicalSize = const Size(1180, 900);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final first = _Backend('@a:test'), second = _Backend('@b:test');
        final gate = Completer<void>();
        second.actionGate = gate;
        addTearDown(() async {
          if (!gate.isCompleted) gate.complete();
          await tester.pumpWidget(const SizedBox());
          await tester.pumpAndSettle();
        });
        await tester.pumpWidget(BloatApp(initialBackends: [first, second]));
        await tester.pumpAndSettle();
        await tester.tap(
          find.byKey(
            ValueKey((
              'space',
              (accountId: second.userId, spaceId: sharedSpace.id),
            )),
          ),
        );
        await tester.pumpAndSettle();
        expect(_shell(tester).controller.backend, same(first));
        await tester.tap(find.byKey(const ValueKey('new-conversation')));
        await tester.pumpAndSettle();
        await tester.tap(
          find.text(switch (action) {
            'create' => 'Create encrypted room…',
            'join' => 'Join a room…',
            _ => 'New direct message…',
          }),
        );
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byKey(
            ValueKey(action == 'create' ? 'create-room-name' : 'room-target'),
          ),
          switch (action) {
            'create' => 'A new room',
            'join' => '#room:test',
            _ => '@peer:test',
          },
        );
        await tester.pump();
        await tester.tap(
          find.byKey(
            ValueKey(action == 'create' ? 'create-room-submit' : 'room-submit'),
          ),
        );
        await tester.pump();
        expect(second.actions, hasLength(1));
        expect(first.actions, isEmpty);
        // The native About menu uses this same app callback even above a modal.
        _shell(tester).onAbout!();
        await tester.pump();
        expect(find.byType(LicensesPanel), findsOneWidget);
        gate.complete();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(find.byType(LicensesPanel), findsOneWidget);
        expect(
          find.byType(CreateRoomDialog, skipOffstage: false),
          findsNothing,
        );
        expect(find.byType(RoomEntryDialog, skipOffstage: false), findsNothing);
        expect(_shell(tester).controller.backend, same(second));
        expect(_shell(tester).controller.selection.value?.id, directRoom.id);
        expect(_shell(tester).controller.conversationObscured.value, isTrue);
        Navigator.of(tester.element(find.byType(LicensesPanel))).pop();
        await tester.pumpAndSettle();
        expect(_shell(tester).controller.conversationObscured.value, isFalse);
        expect(second.actions, hasLength(1));
        expect(tester.takeException(), isNull);
      },
    );
  }

  genericTestWidgets('leave completion closes room details beneath About', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1180, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final backend = _Backend('@a:test');
    final gate = Completer<void>();
    backend.actionGate = gate;
    addTearDown(() async {
      if (!gate.isCompleted) gate.complete();
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
    });
    await tester.pumpWidget(BloatApp(initialBackend: backend));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(ValueKey('room-${sharedRoom.id}')));
    await tester.pumpAndSettle();
    await tester.tap(findGlassTooltip('Room details'));
    await tester.pumpAndSettle();
    expect(find.byType(RoomDetailsDialog), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('leave-room')));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(BloatButton, 'Leave room').last);
    await tester.pump();
    expect(backend.actions, ['leave:${sharedRoom.id}']);
    _shell(tester).onAbout!();
    await tester.pump();
    expect(find.byType(LicensesPanel), findsOneWidget);
    gate.complete();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byType(LicensesPanel), findsOneWidget);
    expect(find.byType(RoomDetailsDialog, skipOffstage: false), findsNothing);
    expect(_shell(tester).controller.selection.value, isNull);
    expect(_shell(tester).controller.conversationObscured.value, isTrue);
    Navigator.of(tester.element(find.byType(LicensesPanel))).pop();
    await tester.pumpAndSettle();
    expect(_shell(tester).controller.conversationObscured.value, isFalse);
    expect(tester.takeException(), isNull);
  });

  genericTestWidgets(
    'message link covered during resolution becomes retryable',
    (tester) async {
      tester.view.physicalSize = const Size(1180, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final backend = _Backend('@a:test');
      final gate = Completer<MessageLocation>();
      backend.linkGate = gate;
      addTearDown(() async {
        if (!gate.isCompleted) {
          gate.complete(
            MessageLocation(roomId: sharedRoom.id, eventId: r'$destination'),
          );
        }
        await tester.pumpWidget(const SizedBox());
        await tester.pumpAndSettle();
      });
      await tester.pumpWidget(BloatApp(initialBackend: backend));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(ValueKey('room-${sharedRoom.id}')));
      await tester.pumpAndSettle();
      final selection = _shell(tester).controller.selection.value;
      await tester.tap(find.byKey(const ValueKey('new-conversation')));
      await tester.pumpAndSettle();
      await tester.tap(find.textContaining('Open Matrix link…'));
      await tester.pumpAndSettle();
      final input = find.widgetWithText(BloatTextField, 'Matrix link');
      await tester.enterText(
        input,
        'https://matrix.to/#/!shared:test/\$destination',
      );
      await tester.tap(find.text('Open link'));
      await tester.pump();
      expect(backend.links, hasLength(1));
      _shell(tester).onAbout!();
      await tester.pump();
      expect(find.byType(LicensesPanel), findsOneWidget);
      gate.complete(
        MessageLocation(roomId: sharedRoom.id, eventId: r'$destination'),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byType(LicensesPanel), findsOneWidget);
      expect(backend.focused, isEmpty);
      expect(_shell(tester).controller.selection.value, same(selection));
      Navigator.of(tester.element(find.byType(LicensesPanel))).pop();
      await tester.pumpAndSettle();
      expect(tester.widget<BloatTextField>(input).enabled, isTrue);
      await tester.tap(find.text('Open link'));
      await tester.pumpAndSettle();
      expect(backend.links, hasLength(2));
      expect(backend.focused, [(sharedRoom.id, r'$destination')]);
      expect(find.text('Open a Matrix link'), findsNothing);
      expect(_shell(tester).controller.conversationObscured.value, isFalse);
      expect(tester.takeException(), isNull);
    },
  );
}
