import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:bloat/app/glass_widgets.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/member_directory.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/features/timeline/irc_message_row.dart';
import 'package:bloat/features/timeline/member_avatars.dart';
import 'package:flutter_test/flutter_test.dart';

import 'chat_controller_test.dart' show ControlledBackend;

void main() {
  test(
    'thumbnail requests coalesce and separate rooms and avatar changes',
    () async {
      final loads = <(String, String, String)>[];
      final response = Completer<Uint8List?>();
      final members = MemberDirectory(
        loadProfile: (_, user) async => (name: user, avatarKey: null),
        loadThumbnail: (room, user, key) {
          loads.add((room, user, key));
          return response.future;
        },
      );
      final first = members.thumbnail('room', 'alice', 'one');
      expect(members.thumbnail('room', 'alice', 'one'), same(first));
      final changed = members.thumbnail('room', 'alice', 'two');
      final other = members.thumbnail('other', 'alice', 'one');
      response.complete(Uint8List(2));
      await Future.wait([first, changed, other]);
      expect(members.thumbnail('room', 'alice', 'one'), same(first));
      expect(loads, hasLength(3));
    },
  );

  testWidgets('reader portraits move to the new message and open a live list', (
    tester,
  ) async {
    final controller = ChatController(ControlledBackend());
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      await controller.dispose();
    });
    const room = ChatRoom(id: '!room:test', name: 'Room');
    final timestamp = DateTime(2026, 11, 2, 10, 14, 30);
    final readers = [
      for (final name in ['alice', 'bob', 'carol', 'dan'])
        (userId: '@$name:test', timestamp: timestamp),
    ];
    var photoLoads = 0;
    final members = MemberDirectory(
      loadProfile: (_, user) async => (
        name: user.substring(1, user.indexOf(':')).toUpperCase(),
        avatarKey: user == '@alice:test' ? 'avatar1' : null,
      ),
      loadThumbnail: (_, _, _) async {
        photoLoads++;
        return base64Decode(
          'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGPQmjABAAIyAUs9rAI+AAAAAElFTkSuQmCC',
        );
      },
    );
    void update(String position) {
      controller.timeline.value = TimelineState(
        room: room,
        messages: [
          for (final event in ['one', 'two'])
            ChatMessage(
              id: event,
              eventId: event,
              senderId: '@alice:test',
              senderName: 'Alice',
              senderAvatar: 'avatar1',
              body: 'Body $event',
              timestamp: timestamp,
              readers: event == position ? readers : const [],
            ),
        ],
      );
    }

    update('one');
    await tester.pumpWidget(
      BloatApplication(
        home: CupertinoPageScaffold(
          child: ValueListenableBuilder<TimelineState>(
            valueListenable: controller.timeline,
            builder: (_, state, _) => Column(
              children: [
                for (final message in state.messages)
                  MessageRow(
                    key: ValueKey(message.id),
                    message: message,
                    usernameColumnWidth: 110,
                    roomId: room.id,
                    members: members,
                    controller: controller,
                  ),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(photoLoads, 1);
    expect(find.text('+1'), findsOneWidget);
    final marker = find.byKey(const ValueKey('read-receipts-one'));
    expect(
      find.descendant(of: marker, matching: find.byType(MemberAvatar)),
      findsNWidgets(3),
    );
    await tester.tap(marker);
    await tester.pumpAndSettle();
    final dialog = find.byType(BloatDialog);
    expect(
      find.descendant(of: dialog, matching: find.text('DAN')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: dialog, matching: find.text('@dan:test')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: dialog, matching: find.textContaining('2026-11-02')),
      findsNWidgets(4),
    );
    update('two');
    await tester.pumpAndSettle();
    expect(find.text('No readers at this message.'), findsOneWidget);
    await tester.tap(find.text('Done'));
    await tester.pumpAndSettle();
    expect(marker, findsNothing);
    expect(find.byKey(const ValueKey('read-receipts-two')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
