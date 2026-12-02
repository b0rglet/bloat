import 'dart:async';

import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/app/symbols.dart';
import 'package:bloat/core/maintenance_backend.dart';
import 'package:bloat/core/account_navigation.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/features/rooms/room_sidebar.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glass/glass.dart' show GlassButton, GlassButtonStyle;

import 'support/room_backend.dart';

class _Backend extends RoomTestBackend {
  _Backend(this.userId) {
    joined = const [
      ChatRoom(id: '!lobby:test', name: 'Lobby', latestActivityMs: 2),
      ChatRoom(id: '!notes:test', name: 'Team  Notes', latestActivityMs: 15),
      ChatRoom(id: '!archive:test', name: 'Archive'),
      ChatRoom(
        id: '!muted:test',
        name: 'Muted favourite',
        latestActivityMs: 100,
        favourite: true,
        notificationMode: RoomNotificationMode.muted,
      ),
    ];
  }

  @override
  final String userId;
}

class _IndexBackend extends _Backend implements SearchIndexStatusBackend {
  _IndexBackend(super.userId);
  final indexUpdates = StreamController<SearchIndexStatus>.broadcast(
    sync: true,
  );
  @override
  Stream<SearchIndexStatus> watchSearchIndex() => indexUpdates.stream;
}

void main() {
  testWidgets(
    'search catch-up appears for the selected account and clears when ready',
    (tester) async {
      final first = _IndexBackend('@one:test'),
          second = _IndexBackend('@two:test');
      final a = ChatController(first)..start(),
          b = ChatController(second)..start();
      Future<void> show(ChatController account) => tester.pumpWidget(
        BloatApplication(
          home: RoomSidebar(
            controller: account,
            onSwitchRoom: () {},
            onToggleTheme: () {},
            onSignOut: () {},
          ),
        ),
      );
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox());
        await tester.runAsync(() => Future.wait([a.dispose(), b.dispose()]));
        await first.indexUpdates.close();
        await second.indexUpdates.close();
      });
      final busy = find.bySemanticsLabel(RegExp('Indexing cached messages'));
      final retry = find.bySemanticsLabel(RegExp('Search indexing paused'));
      await show(a);
      await tester.pump();
      expect(busy, findsNothing);
      expect(first.indexUpdates.hasListener, isTrue);
      first.indexUpdates.add(SearchIndexStatus.indexing);
      await tester.pump();
      expect(busy, findsOneWidget);
      await show(b);
      await tester.pump();
      expect(first.indexUpdates.hasListener, isFalse);
      expect(busy, findsNothing);
      second.indexUpdates.add(SearchIndexStatus.retrying);
      await tester.pump();
      expect(retry, findsOneWidget);
      second.indexUpdates.add(SearchIndexStatus.ready);
      await tester.pump();
      expect(retry, findsNothing);
    },
  );

  for (final (accountCount, grouped) in [(1, false), (2, false), (2, true)]) {
    testWidgets('$accountCount account search and filter (grouped: $grouped)', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(800, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final controllers = [
        for (var i = 0; i < accountCount; i++)
          ChatController(_Backend('@user$i:test'))..start(),
      ];
      final navigation = AccountNavigation(grouped: grouped)
        ..updateAccounts([
          for (var i = 0; i < accountCount; i++)
            AccountView(
              id: '$i',
              userId: controllers[i].backend.userId,
              controller: controllers[i],
            ),
        ]);
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox());
        navigation.dispose();
        await tester.runAsync(
          () => Future.wait(
            controllers.map((controller) => controller.dispose()),
          ),
        );
      });
      await tester.pumpWidget(
        BloatApplication(
          home: Align(
            alignment: Alignment.topLeft,
            child: SizedBox(
              width: 360,
              child: RoomSidebar(
                controller: controllers.first,
                navigation: navigation,
                onSwitchRoom: () {},
                onToggleTheme: () {},
                onSignOut: () {},
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Muted favourite'), findsNWidgets(accountCount));
      await tester.tap(find.byKey(const ValueKey('conversation-sort')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Recent activity'));
      await tester.pumpAndSettle();
      expect(navigation.recentRoomsFirst, isTrue);
      expect(find.text('Muted favourite'), findsNothing);
      expect(
        tester.getTopLeft(find.text('Team  Notes').first).dy,
        lessThan(tester.getTopLeft(find.text('Lobby').first).dy),
      );
      expect(
        tester.getTopLeft(find.text('Lobby').first).dy,
        lessThan(tester.getTopLeft(find.text('Archive').first).dy),
      );
      final owner = controllers.last.backend as _Backend;
      owner.joined = [
        for (final room in owner.joined)
          if (room.name == 'Archive')
            ChatRoom(id: room.id, name: room.name, latestActivityMs: 40)
          else
            room,
      ];
      owner.publish();
      await tester.pumpAndSettle();
      Finder ownerRow(String roomId) => find.byKey(
        accountCount == 1
            ? ValueKey('room-$roomId')
            : ValueKey((accountId: '${accountCount - 1}', roomId: roomId)),
      );
      expect(
        tester.getTopLeft(ownerRow('!archive:test')).dy,
        lessThan(tester.getTopLeft(ownerRow('!notes:test')).dy),
      );
      if (!grouped) {
        expect(
          tester.getTopLeft(find.text('Archive').first).dy,
          lessThan(tester.getTopLeft(find.text('Team  Notes').first).dy),
        );
      }
      final field = find.byKey(const ValueKey('conversation-search'));
      Future<void> search(String query) async {
        await tester.enterText(field, query);
        await tester.pumpAndSettle();
        final input = tester.widget<BloatTextField>(field).controller!;
        expect(input.text, query);
        expect(input.selection, TextSelection.collapsed(offset: query.length));
      }

      await search('  lObBy  ');
      expect(find.text('Lobby'), findsNWidgets(accountCount));
      expect(find.text('Archive'), findsNothing);
      expect(find.text(incomingInvite.name), findsNothing);

      await search('  InViTeD CoNvErSaTiOn  ');
      expect(find.text(incomingInvite.name), findsNWidgets(accountCount));
      expect(find.text('Lobby'), findsNothing);
      await search('  @PEER:TEST  ');
      expect(find.text(incomingInvite.name), findsNWidgets(accountCount));
      expect(find.text('Lobby'), findsNothing);

      await search('  tEaM  nOtEs  ');
      expect(find.text('Team  Notes'), findsNWidgets(accountCount));
      expect(find.text('Lobby'), findsNothing);
      await search(' Team Notes ');
      expect(find.text('Team  Notes'), findsNothing);
      expect(find.text('No conversations found.'), findsOneWidget);

      await search(' \t ');
      for (final name in [
        'Lobby',
        'Team  Notes',
        'Archive',
        incomingInvite.name,
      ]) {
        expect(find.text(name), findsNWidgets(accountCount));
      }
      await search(' no-such-conversation ');
      expect(find.text('No conversations found.'), findsOneWidget);
      expect(find.text('Lobby'), findsNothing);
      expect(find.text(incomingInvite.name), findsNothing);
      await tester.tap(find.text('Clear search'));
      await tester.pumpAndSettle();
      expect(tester.widget<BloatTextField>(field).controller!.text, isEmpty);
      expect(find.text('Lobby'), findsNWidgets(accountCount));

      // An empty filter should explain itself and provide a direct way back.
      await tester.tap(find.byKey(const ValueKey('conversation-filter')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Favourites'));
      await tester.pumpAndSettle();
      expect(
        find.text('Muted conversations are hidden from Recent activity.'),
        findsOneWidget,
      );
      expect(find.text('Lobby'), findsNothing);
      await tester.tap(find.text('Switch to Favourites first'));
      await tester.pumpAndSettle();
      expect(find.text('Muted favourite'), findsNWidgets(accountCount));
      await tester.tap(find.byKey(const ValueKey('conversation-sort')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Recent activity'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Show all conversations'));
      await tester.pumpAndSettle();
      expect(find.text('Lobby'), findsNWidgets(accountCount));
      owner.joined = [
        ...owner.joined,
        const ChatRoom(
          id: '!space:test',
          name: 'Quiet space',
          isSpace: true,
          spaceChildren: ['!muted:test'],
        ),
      ];
      owner.invites = [];
      owner.publish();
      navigation.selectSpace((
        accountId: '${accountCount - 1}',
        spaceId: '!space:test',
      ));
      await tester.pumpAndSettle();
      expect(
        find.text('Muted conversations are hidden from Recent activity.'),
        findsOneWidget,
      );
      expect(find.text('Muted favourite'), findsNothing);
      navigation.selectSpace(null);
      owner.joined = [
        for (final room in owner.joined)
          if (room.id == '!muted:test')
            ChatRoom(
              id: room.id,
              name: room.name,
              latestActivityMs: 100,
              favourite: true,
              notificationMode: RoomNotificationMode.mentionsAndKeywords,
            )
          else
            room,
      ];
      owner.publish();
      await tester.pumpAndSettle();
      expect(find.text('Muted favourite'), findsOneWidget);
      expect(
        tester.getTopLeft(ownerRow('!muted:test')).dy,
        lessThan(tester.getTopLeft(ownerRow('!archive:test')).dy),
      );
      await tester.tap(find.byKey(const ValueKey('conversation-sort')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Favourites first'));
      await tester.pumpAndSettle();
      expect(find.text('Muted favourite'), findsNWidgets(accountCount));
      navigation.selectSpace((
        accountId: '${accountCount - 1}',
        spaceId: '!space:test',
      ));
      owner.joined = [
        for (final room in owner.joined)
          if (room.id == '!notes:test')
            room.withReadCounts(
              unread: 1,
              notifications: 1,
              mentions: 0,
              reminder: false,
            )
          else
            room,
      ];
      owner.publish();
      await tester.pumpAndSettle();
      await search('something else');
      final unreadBubble = find.byKey(
        const ValueKey('show-unread-conversations'),
      );
      final clearMark = find.descendant(
        of: unreadBubble,
        matching: find.byWidgetPredicate(
          (widget) =>
              widget is BloatSymbolIcon && widget.symbol == BloatSymbol.close,
        ),
      );
      expect(clearMark, findsNothing);
      await tester.tap(unreadBubble);
      await tester.pumpAndSettle();
      expect(navigation.selectedSpace, isNull);
      expect(find.text('Team  Notes'), findsOneWidget);
      expect(find.text('Lobby'), findsNothing);
      // While the filter is on the bubble reads as switched on and offers the
      // way back, even once everything is read.
      final semantics = tester.ensureSemantics();
      expect(
        tester.widget<GlassButton>(unreadBubble).style,
        GlassButtonStyle.filled,
      );
      expect(clearMark, findsOneWidget);
      expect(
        tester.getSemantics(unreadBubble),
        isSemantics(
          isButton: true,
          hasToggledState: true,
          isToggled: true,
          label: 'Showing 1 unread conversation. Show all conversations',
        ),
      );
      owner.joined = [
        for (final room in owner.joined)
          if (room.id == '!notes:test')
            room.withReadCounts(
              unread: 0,
              notifications: 0,
              mentions: 0,
              reminder: false,
            )
          else
            room,
      ];
      owner.publish();
      await tester.pumpAndSettle();
      expect(find.text('Team  Notes'), findsNothing);
      expect(find.text('Lobby'), findsNothing);
      expect(find.text('0 unread'), findsOneWidget);
      expect(clearMark, findsOneWidget);
      await tester.tap(unreadBubble);
      await tester.pumpAndSettle();
      expect(find.text('Lobby'), findsNWidgets(accountCount));
      expect(find.text('All conversations'), findsOneWidget);
      // With nothing unread and the filter off, the bubble goes away again.
      expect(unreadBubble, findsNothing);
      owner.joined = [
        for (final room in owner.joined)
          if (room.id == '!notes:test')
            room.withReadCounts(
              unread: 2,
              notifications: 2,
              mentions: 0,
              reminder: false,
            )
          else
            room,
      ];
      owner.publish();
      await tester.pumpAndSettle();
      expect(
        tester.widget<GlassButton>(unreadBubble).style,
        GlassButtonStyle.tinted,
      );
      expect(clearMark, findsNothing);
      expect(
        tester.getSemantics(unreadBubble),
        isSemantics(
          hasToggledState: true,
          isToggled: false,
          label: 'Show 1 unread conversation across all spaces',
        ),
      );
      semantics.dispose();
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('choosing a room rebuilds only the rows it selects and leaves', (
    tester,
  ) async {
    final backend = _Backend('@one:test');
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
    GlassButton row(String id) =>
        tester.widget<GlassButton>(find.byKey(ValueKey('room-$id')));
    ChatRoom room(String id) =>
        controller.rooms.value.firstWhere((room) => room.id == id);
    final archive = row('!archive:test');
    await controller.selectRoom(room('!lobby:test'));
    await tester.pumpAndSettle();
    expect(row('!lobby:test').style, GlassButtonStyle.tinted);
    await controller.selectRoom(room('!notes:test'));
    await tester.pumpAndSettle();
    expect(row('!lobby:test').style, GlassButtonStyle.plain);
    expect(row('!notes:test').style, GlassButtonStyle.tinted);
    // A row the selection never touched is the widget it was: it was not
    // rebuilt, nor was the list sorted again.
    expect(identical(row('!archive:test'), archive), isTrue);
    expect(tester.takeException(), isNull);
  });
}
