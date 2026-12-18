import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/account_navigation.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/room_list_filter.dart';
import 'package:bloat/features/rooms/room_sidebar.dart';
import 'package:flutter_test/flutter_test.dart';

import 'concurrent_threads_test.dart' show PaneBackend;
import 'thread_panes_test.dart' show settleController;

void main() {
  test('filters include mentions beyond the bounded thread preview', () {
    const room = ChatRoom(
      id: '!r:test',
      name: 'Planning',
      unreadThreads: [
        (root: r'$visible', unread: 1, notifications: 0, mentions: 0),
      ],
      unreadThreadTotals: (threads: 2, notifications: 1, mentions: 1),
    );
    expect(RoomListFilter.unread.includes(room), isTrue);
    expect(RoomListFilter.mentions.includes(room), isTrue);
  });

  test(
    'main-room read projection preserves unread threads and their mentions',
    () {
      const room = ChatRoom(
        id: '!r:test',
        name: 'Planning',
        unreadCount: 3,
        unreadThreads: [
          (root: r'$discussion', unread: 5, notifications: 2, mentions: 1),
        ],
      );
      final readMain = room.withReadCounts(
        unread: 0,
        notifications: 0,
        mentions: 0,
        reminder: false,
      );
      expect(readMain.unreadThreads, room.unreadThreads);
      expect(RoomListFilter.unread.includes(readMain), isTrue);
      expect(RoomListFilter.mentions.includes(readMain), isTrue);
    },
  );

  for (final multiple in [false, true]) {
    testWidgets(
      'unread thread list opens the owning account and thread (multiple: $multiple)',
      (tester) async {
        final first = ChatController(PaneBackend())..start();
        final second = multiple
            ? (ChatController(PaneBackend())..start())
            : first;
        final navigation = AccountNavigation();
        try {
          await tester.pump();
          const room = ChatRoom(
            id: '!shared:test',
            name: 'Planning',
            unreadThreads: [
              (root: r'$one', unread: 4, notifications: 1, mentions: 0),
              (root: r'$two', unread: 2, notifications: 1, mentions: 1),
            ],
          );
          first.rooms.value = const [
            ChatRoom(id: '!shared:test', name: 'Planning'),
          ];
          second.rooms.value = const [room];
          navigation.updateAccounts([
            AccountView(id: 'first', userId: '@first:test', controller: first),
            if (multiple)
              AccountView(
                id: 'second',
                userId: '@second:test',
                controller: second,
              ),
          ]);
          await tester.pumpWidget(
            BloatApplication(
              home: RoomSidebar(
                controller: first,
                navigation: navigation,
                onSwitchRoom: () {},
                onToggleTheme: () {},
                onSignOut: () {},
              ),
            ),
          );
          await tester.pumpAndSettle();
          if (multiple) {
            navigation.selectSpace((
              accountId: 'first',
              spaceId: '!elsewhere:test',
            ));
            await tester.pumpAndSettle();
          } else {
            await tester.tap(
              find.bySemanticsLabel('Show unread threads in Planning').first,
            );
            await tester.pumpAndSettle();
            expect(find.textContaining('4 unread'), findsOneWidget);
            await tester.tap(find.text('Done'));
            await tester.pumpAndSettle();
          }
          await tester.tap(find.text('Unread threads · 2'));
          await tester.pumpAndSettle();
          final mentioned = find.textContaining('2 unread · 1 mention');
          expect(mentioned, findsOneWidget);
          expect(
            tester.getTopLeft(mentioned).dy,
            lessThan(tester.getTopLeft(find.textContaining('4 unread')).dy),
          );
          expect(second.threadTargetRoot.value, isNull);
          // A receipt synced from another device updates the open list in place.
          second.rooms.value = [
            ChatRoom(
              id: room.id,
              name: room.name,
              unreadThreads: [room.unreadThreads.last],
            ),
          ];
          await tester.pumpAndSettle();
          expect(find.textContaining('4 unread'), findsNothing);
          await tester.tap(mentioned);
          await tester.pumpAndSettle();
          expect(navigation.activeAccountId, multiple ? 'second' : 'first');
          expect(navigation.selectedSpace, isNull);
          expect(second.threadTargetRoot.value, r'$two');
          expect(second.selection.value?.id, room.id);
          if (multiple) expect(first.threadTargetRoot.value, isNull);
        } finally {
          await tester.pumpWidget(const SizedBox());
          navigation.dispose();
          for (final controller in {first, second}) {
            await settleController(tester, controller.dispose());
          }
        }
      },
    );
  }
}
