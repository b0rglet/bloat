import 'package:bloat/app/mobile_shell.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/app/settings_panel.dart';
import 'package:bloat/core/account_backend.dart';
import 'package:bloat/core/account_navigation.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/features/rooms/room_sidebar.dart';
import 'package:flutter_test/flutter_test.dart';

import 'concurrent_threads_test.dart' show PaneBackend;
import 'thread_panes_test.dart' show settleController;

const _offer = DeviceVerificationOffer(
  id: 'flow',
  userId: '@b:test',
  deviceId: 'PHONE',
);

void main() {
  testWidgets('the sidebar offers each account its own verification requests', (
    tester,
  ) async {
    final first = ChatController(PaneBackend())..start();
    final second = ChatController(PaneBackend())..start();
    final navigation = AccountNavigation();
    final actions = <(String, String)>[];
    var settings = 0;
    try {
      await tester.pump();
      Future<void> show({AccountNavigation? accounts}) async {
        await tester.pumpWidget(
          BloatApplication(
            home: RoomSidebar(
              controller: first,
              navigation: accounts,
              onSwitchRoom: () {},
              onToggleTheme: () {},
              onSignOut: () {},
              onAccountSettings: () => settings++,
              onAccountAction: (id, action) => actions.add((id, action)),
            ),
          ),
        );
        await tester.pumpAndSettle();
      }

      // One account: its requests open its settings.
      await show();
      expect(find.textContaining('Review verification requests'), findsNothing);
      first.verificationOffers.value = const [_offer];
      await tester.pump();
      await tester.tap(find.text('Review verification requests (1)'));
      expect(settings, 1);
      first.verificationOffers.value = const [];
      // Several accounts: a request for the inactive one shows and opens that
      // account's settings.
      navigation.updateAccounts([
        AccountView(id: 'a', userId: '@a:test', controller: first),
        AccountView(id: 'b', userId: '@b:test', controller: second),
      ]);
      await show(accounts: navigation);
      expect(find.textContaining('Review verification requests'), findsNothing);
      second.verificationOffers.value = const [_offer];
      await tester.pump();
      await tester.tap(
        find.text('Review verification requests for @b:test (1)'),
      );
      expect(actions, [('b', 'settings')]);
      first.verificationOffers.value = const [_offer, _offer];
      await tester.pump();
      expect(
        find.text('Review verification requests for @a:test (2)'),
        findsOneWidget,
      );
      // An answered or expired request disappears.
      second.verificationOffers.value = const [];
      await tester.pump();
      expect(
        find.text('Review verification requests for @b:test (1)'),
        findsNothing,
      );
      expect(settings, 1);
    } finally {
      await tester.pumpWidget(const SizedBox());
      navigation.dispose();
      for (final controller in [first, second]) {
        await settleController(tester, controller.dispose());
      }
    }
  });

  testWidgets('the phone Chats list offers each account its requests', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 844);
    addTearDown(tester.view.reset);
    final first = ChatController(PaneBackend())..start();
    final second = ChatController(PaneBackend())..start();
    final navigation = AccountNavigation()
      ..updateAccounts([
        AccountView(id: 'a', userId: '@a:test', controller: first),
        AccountView(id: 'b', userId: '@b:test', controller: second),
      ]);
    final opened = <(SettingsSection?, String?)>[];
    try {
      await tester.pumpWidget(
        BloatApplication(
          home: MobileShell(
            controller: first,
            navigation: navigation,
            onSettings: (section, _, [account]) =>
                opened.add((section, account)),
            onAddAccount: () {},
            onLogout: () async {},
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('Review verification requests'), findsNothing);
      second.verificationOffers.value = const [_offer];
      await tester.pump();
      await tester.tap(
        find.text('Review verification requests for @b:test (1)'),
      );
      expect(opened, [(SettingsSection.accounts, 'b')]);
      second.verificationOffers.value = const [];
      await tester.pump();
      expect(find.textContaining('Review verification requests'), findsNothing);
    } finally {
      await tester.pumpWidget(const SizedBox());
      navigation.dispose();
      for (final controller in [first, second]) {
        await settleController(tester, controller.dispose());
      }
    }
  });
}
