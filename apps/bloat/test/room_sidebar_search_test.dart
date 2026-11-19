import 'dart:async';

import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/maintenance_backend.dart';
import 'package:bloat/core/account_navigation.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/features/rooms/room_sidebar.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/room_backend.dart';

class _Backend extends RoomTestBackend {
  _Backend(this.userId) {
    joined = const [
      ChatRoom(id: '!lobby:test', name: 'Lobby'),
      ChatRoom(id: '!notes:test', name: 'Team  Notes'),
      ChatRoom(id: '!archive:test', name: 'Archive'),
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
      expect(find.textContaining('No favourites here yet.'), findsOneWidget);
      expect(find.text('Lobby'), findsNothing);
      await tester.tap(find.text('Show all conversations'));
      await tester.pumpAndSettle();
      expect(find.text('Lobby'), findsNWidgets(accountCount));
      expect(tester.takeException(), isNull);
    });
  }
}
