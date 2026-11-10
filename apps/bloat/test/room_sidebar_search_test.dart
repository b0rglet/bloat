import 'package:bloat/app/native_widgets.dart';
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

void main() {
  for (final accountCount in [1, 2]) {
    testWidgets('$accountCount account search trims only outer whitespace', (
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
      final navigation = AccountNavigation(grouped: false)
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
      expect(tester.takeException(), isNull);
    });
  }
}
