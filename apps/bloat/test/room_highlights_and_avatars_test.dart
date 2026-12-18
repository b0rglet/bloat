import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/account_navigation.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/room_features_backend.dart';
import 'package:bloat/features/rooms/room_sidebar.dart';
import 'package:bloat/features/rooms/room_highlights_dialog.dart';
import 'package:bloat/features/rooms/spaces_rail.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/multi_account_backend.dart';

const mentionedRoom = ChatRoom(
  id: '!shared:test',
  name: 'Mentioned room',
  unreadCount: 4,
  mentionCount: 1,
);
const picturedSpace = ChatRoom(
  id: '!space:test',
  name: 'Pictured',
  isSpace: true,
  avatar: 'first',
);
const _target = (
  eventId: r'$outside',
  sender: '@peer:test',
  timestampMs: 12345678,
  threadRoot: null,
);

class _Backend extends MultiAccountBackend
    implements RoomHighlightsBackend, RoomAvatarBackend {
  _Backend(super.name) {
    joined = [mentionedRoom, picturedSpace];
  }
  final queries = <(bool, String?)>[];
  final images = <String>[];
  final pending = Completer<Uint8List?>();

  @override
  Future<RoomHighlightPage> roomHighlights(
    String room, {
    required bool cached,
    String? from,
  }) async {
    queries.add((cached, from));
    if (cached) return (events: <RoomHighlight>[], next: null);
    if (from == null) return (events: <RoomHighlight>[], next: 'older');
    return (events: [_target], next: null);
  }

  @override
  Future<Uint8List?> roomThumbnail(String room, String avatar) async {
    images.add(avatar);
    return avatar == 'first' ? pending.future : null;
  }
}

class _MissingHighlightBackend implements RoomHighlightsBackend {
  final pages = <String?>[];
  bool fail = true;
  @override
  Future<RoomHighlightPage> roomHighlights(
    String room, {
    required bool cached,
    String? from,
  }) async {
    if (cached) return (events: <RoomHighlight>[], next: null);
    pages.add(from);
    final index = int.parse(from ?? '0');
    if (index == 5 && fail) throw const ChatFailure('Offline');
    return (events: <RoomHighlight>[], next: index < 5 ? '${index + 1}' : null);
  }
}

void main() {
  testWidgets(
    'an unresolved badge distinguishes partial history, retry and end of history',
    (tester) async {
      final backend = _MissingHighlightBackend();
      await tester.pumpWidget(
        BloatApplication(
          home: RoomHighlightsDialog(room: mentionedRoom, backend: backend),
        ),
      );
      await tester.pumpAndSettle();
      expect(backend.pages, [null, '1', '2', '3', '4']);
      expect(find.textContaining('checked so far'), findsOneWidget);
      await tester.tap(find.text('Search older messages'));
      await tester.pumpAndSettle();
      expect(find.text('Offline'), findsOneWidget);
      backend.fail = false;
      await tester.tap(find.text('Retry'));
      await tester.pumpAndSettle();
      expect(backend.pages.sublist(5), ['5', '5']);
      expect(
        find.textContaining(
          'No matching message was found in accessible history',
        ),
        findsOneWidget,
      );
      expect(find.text('Search older messages'), findsNothing);
    },
  );
  testWidgets('sidebar rooms show their picture and keep the lock badge', (
    tester,
  ) async {
    const pictured = ChatRoom(
      id: '!pictured:test',
      name: 'Pictured room',
      encrypted: true,
      avatar: 'first',
    );
    final backend = _Backend('@u0:test')..joined = [mentionedRoom, pictured];
    final controller = ChatController(backend)..start();
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox());
      await tester.runAsync(controller.dispose);
    });
    await tester.pumpWidget(
      BloatApplication(
        home: RoomSidebar(
          controller: controller,
          onSwitchRoom: () {},
          onToggleTheme: () {},
          onSignOut: () {},
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(backend.images, ['first']);
    final avatar = find.byKey(const ValueKey('room-avatar-!pictured:test'));
    expect(avatar, findsOneWidget);
    final titleX = tester.getTopLeft(find.text(mentionedRoom.name)).dx;
    expect(tester.getTopLeft(find.text(pictured.name)).dx, titleX);
    expect(
      find.byKey(const ValueKey('room-avatar-${'!shared:test'}')),
      findsNothing,
    );
    expect(
      find.descendant(of: avatar, matching: find.byType(Image)),
      findsNothing,
    );
    final locks = find.descendant(
      of: avatar,
      matching: find.byIcon(CupertinoIcons.lock),
    );
    expect(locks, findsOneWidget);
    expect(tester.widget<Icon>(locks).size, 16);
    backend.pending.complete(
      base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGPQmjABAAIyAUs9rAI+AAAAAElFTkSuQmCC',
      ),
    );
    await tester.pumpAndSettle();
    expect(
      find.descendant(of: avatar, matching: find.byType(Image)),
      findsOneWidget,
    );
    final image = find.descendant(of: avatar, matching: find.byType(Image));
    expect(tester.getTopLeft(find.text(pictured.name)).dx, titleX);
    final provider = tester.widget<Image>(image).image;
    await tester.runAsync(() => precacheImage(provider, tester.element(image)));
    await tester.pump();
    expect(locks, findsOneWidget);
    expect(tester.widget<Icon>(locks).size, 8);
    expect(tester.takeException(), isNull);
  });
  for (final accounts in [1, 2]) {
    testWidgets(
      'mention badge opens the exact historical event for its owner ($accounts accounts)',
      (tester) async {
        final backends = [
          for (int i = 0; i < accounts; i++) _Backend('@u$i:test'),
        ];
        final controllers = backends
            .map((b) => ChatController(b)..start())
            .toList();
        final navigation = AccountNavigation(grouped: false)
          ..updateAccounts([
            for (var i = 0; i < accounts; i++)
              AccountView(
                id: '$i',
                userId: backends[i].userId,
                controller: controllers[i],
              ),
          ]);
        addTearDown(() async {
          await tester.pumpWidget(const SizedBox());
          navigation.dispose();
          await tester.runAsync(
            () => Future.wait(controllers.map((c) => c.dispose())),
          );
        });
        await tester.pumpWidget(
          BloatApplication(
            home: RoomSidebar(
              controller: controllers.first,
              navigation: navigation,
              onSwitchRoom: () {},
              onToggleTheme: () {},
              onSignOut: () {},
            ),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('@1').last);
        await tester.pumpAndSettle();
        expect(backends.last.queries, [
          (true, null),
          (false, null),
          (false, 'older'),
        ]);
        expect(
          find.text('Mentions and highlights · Mentioned room'),
          findsOneWidget,
        );
        expect(navigation.activeAccountId, '0');
        await tester.tap(find.byKey(const ValueKey(r'$outside')));
        await tester.pumpAndSettle();
        expect(navigation.activeAccountId, '${accounts - 1}');
        expect(backends.last.focused, [(mentionedRoom.id, _target.eventId)]);
        expect(
          controllers.last.selectedSearchResult.value?.eventId,
          _target.eventId,
        );
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'Space avatars follow the room and account across sync updates ($accounts accounts)',
      (tester) async {
        final backends = [
          for (int i = 0; i < accounts; i++) _Backend('@u$i:test'),
        ];
        final controllers = backends
            .map((b) => ChatController(b)..start())
            .toList();
        final navigation = AccountNavigation()
          ..updateAccounts([
            for (var i = 0; i < accounts; i++)
              AccountView(
                id: '$i',
                userId: backends[i].userId,
                controller: controllers[i],
              ),
          ]);
        addTearDown(() async {
          await tester.pumpWidget(const SizedBox());
          navigation.dispose();
          await tester.runAsync(
            () => Future.wait(controllers.map((c) => c.dispose())),
          );
        });
        await tester.pumpWidget(
          BloatApplication(
            home: SpacesRail(
              controller: controllers.first,
              navigation: navigation,
            ),
          ),
        );
        await tester.pumpAndSettle();
        for (final backend in backends) {
          expect(backend.images, ['first']);
          backend.publish();
        }
        await tester.pump();
        final owner = backends.last;
        owner.joined = [
          mentionedRoom,
          const ChatRoom(
            id: '!space:test',
            name: 'Changed studio',
            isSpace: true,
            avatar: 'second',
          ),
        ];
        owner.publish();
        await tester.pumpAndSettle();
        expect(owner.images, ['first', 'second']);
        for (final backend in backends) {
          backend.pending.complete(
            base64Decode(
              'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGPQmjABAAIyAUs9rAI+AAAAAElFTkSuQmCC',
            ),
          );
        }
        await tester.pumpAndSettle();
        expect(find.text('CS'), findsOneWidget);
        expect(find.byType(Image), findsNWidgets(accounts - 1));
      },
    );
  }
}
