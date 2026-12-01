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
import 'support/generic_platform.dart';

void main() {
  useGenericPlatform();
  genericTestWidgets(
    'member avatars preserve the encoded aspect ratio and enforce dimension limits',
    (tester) async {
      // Grayscale PNGs with ordinary pixel counts. The second is a wide, one-pixel strip.
      for (final (width, encoded) in [
        (
          120,
          'iVBORw0KGgoAAAANSUhEUgAAAHgAAAA8CAAAAACIxiF0AAAAHklEQVR4nO3BgQAAAADDoPlTH+ECVQEAAAAAAAB8AxxcAAFmR7oxAAAAAElFTkSuQmCC',
        ),
        (
          8193,
          'iVBORw0KGgoAAAANSUhEUgAAIAEAAAABCAAAAAC84hSCAAAAH0lEQVR4nO3BAQ0AAADCoPdPbQ43oAAAAAAAAACAfwMgAgABp80LZwAAAABJRU5ErkJggg==',
        ),
      ]) {
        final members = MemberDirectory(
          loadProfile: (_, _) async => (name: 'A', avatarKey: 'pic'),
          loadThumbnail: (_, _, _) async => base64Decode(encoded),
        );
        await tester.pumpWidget(
          BloatApplication(
            home: MemberAvatar(
              key: ValueKey(width),
              name: 'Alice',
              user: '@a:test',
              room: '!r:test',
              avatar: 'pic',
              directory: members,
            ),
          ),
        );
        await tester.pump();
        final provider = tester.widget<Image>(find.byType(Image)).image;
        final result = await tester.runAsync(() async {
          final value = Completer<Object>();
          final stream = provider.resolve(ImageConfiguration.empty);
          final listener = ImageStreamListener(
            (image, _) {
              if (!value.isCompleted) {
                value.complete(
                  Size(
                    image.image.width.toDouble(),
                    image.image.height.toDouble(),
                  ),
                );
              }
              image.dispose();
            },
            onError: (Object error, _) {
              if (!value.isCompleted) value.complete(error);
            },
          );
          stream.addListener(listener);
          try {
            return await value.future.timeout(const Duration(seconds: 8));
          } finally {
            stream.removeListener(listener);
          }
        });
        if (width == 120) {
          expect(result, const Size(64, 32));
        } else {
          expect(result, isA<FormatException>());
        }
      }
      await tester.pumpWidget(const SizedBox());
    },
  );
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

  genericTestWidgets(
    'reader portraits move to the new message and open a live list',
    (tester) async {
      final controller = ChatController(ControlledBackend());
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await controller.dispose();
      });
      const room = ChatRoom(id: '!room:test', name: 'Room');
      final timestamp = DateTime(2026, 11, 2, 10, 14, 30);
      final readers = [
        for (final name in ['bob', 'carol', 'dan', 'alice'])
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
      void update(String position, List<MessageReader> atPosition) {
        controller.timeline.value = TimelineState(
          room: room,
          messages: [
            for (final event in ['one', 'two', 'three'])
              ChatMessage(
                id: event,
                eventId: event,
                senderId: event == 'two' ? '@alice:test' : '@owner:test',
                senderName: event == 'two' ? 'Alice' : 'Owner',
                senderAvatar: event == 'two' ? 'avatar1' : null,
                body: 'Body $event',
                timestamp: timestamp,
                readers: event == position ? atPosition : const [],
              ),
          ],
        );
      }

      Finder aliceAvatarIn(Finder parent) => find.descendant(
        of: parent,
        matching: find.byWidgetPredicate(
          (widget) => widget is MemberAvatar && widget.user == '@alice:test',
        ),
      );
      // Alice's receipt starts on another person's message and moves to her reply.
      update('one', [readers.last, ...readers.take(3)]);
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
      expect(aliceAvatarIn(marker), findsOneWidget);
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
        find.descendant(
          of: dialog,
          matching: find.textContaining('2026-11-02'),
        ),
        findsNWidgets(4),
      );
      update('two', readers);
      await tester.pumpAndSettle();
      expect(find.text('No readers at this message.'), findsOneWidget);
      await tester.tap(find.text('Done'));
      await tester.pumpAndSettle();
      expect(marker, findsNothing);
      final reply = find.byKey(const ValueKey('two'));
      final replyMarker = find.byKey(const ValueKey('read-receipts-two'));
      // Her read position is on her reply, and the reply still shows her
      // avatar beside her name: one in the marker, one in the name column.
      expect(aliceAvatarIn(replyMarker), findsOneWidget);
      expect(aliceAvatarIn(reply), findsNWidgets(2));
      expect(
        find.descendant(of: reply, matching: find.text('Alice')),
        findsOneWidget,
      );
      // On a narrow pane the author remains visible in the single receipt slot.
      await tester.binding.setSurfaceSize(const Size(260, 600));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpAndSettle();
      expect(
        find.descendant(of: replyMarker, matching: find.byType(MemberAvatar)),
        findsOneWidget,
      );
      expect(aliceAvatarIn(replyMarker), findsOneWidget);
      expect(aliceAvatarIn(reply), findsNWidgets(2));
      await tester.binding.setSurfaceSize(null);
      // Once she reads further the receipt moves and her reply retains its sender avatar.
      update('three', [readers.last]);
      await tester.pumpAndSettle();
      expect(replyMarker, findsNothing);
      expect(aliceAvatarIn(reply), findsOneWidget);
      expect(
        aliceAvatarIn(find.byKey(const ValueKey('read-receipts-three'))),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    },
  );
}
