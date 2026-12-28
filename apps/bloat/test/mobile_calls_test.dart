import 'package:bloat/app/bloat_app.dart';
import 'package:bloat/app/mobile_shell.dart';
import 'package:bloat/app/mobile_side_navigation.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/call_backend.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/preview_backend.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'call_coordinator_test.dart' show FakeCallBackend, connected;

const _room = ChatRoom(
  id: '!preview-0:local.preview',
  name: 'Mobile engineering discussion',
  encrypted: true,
);
const _otherRoom = ChatRoom(
  id: '!preview-1:local.preview',
  name: 'General',
  encrypted: true,
);

class _Backend extends ThreadedPreviewBackend implements CallBackend {
  _Backend([this.userId = '@reader:test']);
  @override
  final String userId;
  final voice = FakeCallBackend();

  @override
  Stream<RoomListUpdate> watchRooms() => Stream.value(
    const RoomListUpdate(
      status: ConnectionStatus.online,
      rooms: [_room, _otherRoom],
    ),
  );

  @override
  bool get canJoinCalls => true;

  @override
  Future<JoinedCall> joinCall(String roomId) => voice.joinCall(roomId);

  @override
  Stream<List<String>> watchRoomCall(String roomId) =>
      voice.watchRoomCall(roomId);
}

void main() {
  void phoneTest(String name, WidgetTesterCallback body) =>
      testWidgets(name, (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(390, 844);
        tester.view.viewPadding = const FakeViewPadding(top: 54, bottom: 34);
        addTearDown(tester.view.reset);
        final messenger = tester.binding.defaultBinaryMessenger;
        const channel = EventChannel('fold_layout/layout');
        messenger.setMockStreamHandler(
          channel,
          MockStreamHandler.inline(onListen: (_, _) {}),
        );
        addTearDown(() => messenger.setMockStreamHandler(channel, null));
        await body(tester);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
      }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  phoneTest('room title fits beside call, search and threads on small phones', (
    tester,
  ) async {
    await tester.pumpWidget(BloatApp(initialBackend: _Backend()));
    await tester.pumpAndSettle();
    await tester.tap(find.text(_room.name));
    await tester.pumpAndSettle();
    final title = find.byKey(const ValueKey('mobile-room-title'));
    final text = find.descendant(of: title, matching: find.text(_room.name));
    for (final width in [320.0, 375.0, 430.0]) {
      tester.view.physicalSize = Size(width, 720);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(tester.getSize(text).width, greaterThanOrEqualTo(80));
      expect(title.hitTestable(), findsOneWidget);
      expect(find.byType(MobileToolbarButton).hitTestable(), findsNWidgets(4));
      if (width == 430) expect(tester.getCenter(title).dx, width / 2);
    }
  });

  final back = find.byKey(const ValueKey('back-to-chats'));
  final join = find.byKey(const ValueKey('mobile-conversation-call'));
  final returnToCall = find.byKey(const ValueKey('return-to-call'));
  final mute = find.byKey(const ValueKey('conversation-call-microphone'));
  final leave = find.byKey(const ValueKey('conversation-call-leave'));

  phoneTest(
    'voice controls and the chat filter fit above a landscape keyboard',
    (tester) async {
      final backend = _Backend();
      await tester.pumpWidget(BloatApp(initialBackend: backend));
      await tester.pumpAndSettle();
      final owner = tester
          .widget<MobileShell>(find.byType(MobileShell))
          .controller;
      await owner.calls!.join(_room.id);
      backend.voice.calls.single.controller.add(connected());
      await tester.pumpAndSettle();
      tester.view.physicalSize = const Size(844, 390);
      tester.view.viewPadding = const FakeViewPadding(
        left: 54,
        right: 54,
        bottom: 21,
      );
      await tester.pumpAndSettle();
      final filter = find.byType(CupertinoSearchTextField);
      await tester.tap(filter);
      tester.view.viewInsets = const FakeViewPadding(bottom: 240);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(filter.hitTestable(), findsOneWidget);
      expect(leave.hitTestable(), findsOneWidget);
      expect(tester.getRect(filter).bottom, lessThanOrEqualTo(150));
      final field = find.descendant(
        of: filter,
        matching: find.byType(EditableText),
      );
      expect(tester.widget<EditableText>(field).focusNode.hasFocus, isTrue);
      tester.view.resetViewInsets();
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('conversation-sort')), findsOneWidget);
    },
  );

  phoneTest('the call header stays reachable while reading older messages', (
    tester,
  ) async {
    final backend = _Backend();
    await tester.pumpWidget(BloatApp(initialBackend: backend));
    await tester.pumpAndSettle();
    await tester.tap(find.text(_room.name));
    await tester.pumpAndSettle();
    final owner = tester
        .widget<MobileShell>(find.byType(MobileShell))
        .controller;
    await tester.drag(
      find.byKey(const ValueKey('timeline-viewport')),
      const Offset(0, 500),
    );
    await tester.pumpAndSettle();
    expect(join.hitTestable(), findsNothing);
    await owner.calls!.join(_room.id);
    backend.voice.calls.single.controller.add(connected());
    await tester.pumpAndSettle();
    expect(mute.hitTestable(), findsOneWidget);
    expect(leave.hitTestable(), findsOneWidget);
    expect(returnToCall, findsNothing);
    await tester.tap(leave);
    await tester.pumpAndSettle();
    expect(join.hitTestable(), findsNothing);
  });

  phoneTest(
    'Chats, a different room and Threads keep voice controls reachable',
    (tester) async {
      final backend = _Backend();
      await tester.pumpWidget(BloatApp(initialBackend: backend));
      await tester.pumpAndSettle();
      final owner = tester
          .widget<MobileShell>(find.byType(MobileShell))
          .controller;
      await tester.tap(find.text(_room.name));
      await tester.pumpAndSettle();
      await tester.tap(join);
      await tester.pumpAndSettle();
      final call = backend.voice.calls.single;
      call.controller.add(connected());
      await tester.pumpAndSettle();
      expect(returnToCall, findsNothing);
      expect(mute.hitTestable(), findsOneWidget);
      await tester.tap(back);
      await tester.pumpAndSettle();
      expect(returnToCall.hitTestable(), findsOneWidget);
      await tester.tap(mute);
      await tester.pumpAndSettle();
      expect(call.microphone, [false]);
      call.controller.add(connected(microphone: false));
      await tester.tap(find.text(_otherRoom.name));
      await tester.pumpAndSettle();
      expect(owner.selection.value?.id, _otherRoom.id);
      expect(leave.hitTestable(), findsOneWidget);
      await tester.tap(returnToCall);
      await tester.pumpAndSettle();
      expect(owner.selection.value?.id, _room.id);
      expect(returnToCall, findsNothing);

      owner.showThreads();
      await tester.pumpAndSettle();
      expect(returnToCall.hitTestable(), findsOneWidget);
      await tester.tap(returnToCall);
      await tester.pumpAndSettle();
      expect(owner.threadSidebarOpen.value, isFalse);
      expect(returnToCall, findsNothing);
      await tester.tap(back);
      await tester.pumpAndSettle();
      await tester.tap(leave);
      await tester.pumpAndSettle();
      expect(call.leaves, 1);
      expect(returnToCall, findsNothing);
    },
  );

  phoneTest('a call follows its account across account switches and a split', (
    tester,
  ) async {
    final owner = _Backend(), other = _Backend('@second:test');
    await tester.pumpWidget(BloatApp(initialBackends: [owner, other]));
    await tester.pumpAndSettle();
    final nav = tester.widget<MobileShell>(find.byType(MobileShell)).navigation;
    Finder row(_Backend backend) =>
        find.byKey(ValueKey((accountId: backend.userId, roomId: _room.id)));
    await tester.tap(row(owner));
    await tester.pumpAndSettle();
    await tester.tap(join);
    await tester.pumpAndSettle();
    final call = owner.voice.calls.single;
    call.controller.add(connected());
    await tester.pumpAndSettle();
    await tester.tap(back);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('mobile-tab-Account')));
    await tester.pumpAndSettle();
    await tester.tap(find.text(other.userId));
    await tester.pumpAndSettle();
    expect(nav.activeAccountId, other.userId);
    expect(returnToCall.hitTestable(), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('mobile-tab-Chats')));
    await tester.pumpAndSettle();
    await tester.tap(row(other));
    await tester.pumpAndSettle();
    expect(
      find.text('In call · ${_room.name} · ${owner.userId}'),
      findsOneWidget,
    );
    tester.view.physicalSize = const Size(1024, 768);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('mobile-detail')), findsOneWidget);
    await tester.tap(mute);
    await tester.pumpAndSettle();
    expect(call.microphone, [false]);
    expect(other.voice.calls, isEmpty);
    await tester.tap(returnToCall);
    await tester.pumpAndSettle();
    expect(nav.activeAccountId, owner.userId);
    expect(returnToCall, findsNothing);
    expect(leave.hitTestable(), findsOneWidget);
  });
}
