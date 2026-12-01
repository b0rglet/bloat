import 'package:bloat/app/account_navigation_scope.dart';
import 'package:bloat/app/desktop_shell.dart';
import 'package:bloat/app/glass_widgets.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/account_navigation.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/conversation_tools_backend.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/features/rooms/spaces_rail.dart';
import 'package:bloat/platform/desktop_shortcuts.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/multi_account_backend.dart';
import 'support/glass_finders.dart';

class _PinsBackend extends MultiAccountBackend implements RoomPinsBackend {
  _PinsBackend(super.accountUser);
  @override
  Future<bool> canPinMessages(String room) async => false;
  @override
  Future<List<String>> pinnedMessages(String room) async => [r'$pinned'];
  @override
  Future<String?> messagePreview(String room, String event) async =>
      'Pinned decision';
  @override
  Future<void> setMessagePin(String room, String event, bool pin) async {}
}

void main() {
  testWidgets(
    'Spaces disambiguates repeated local names and preserves the full server address',
    (tester) async {
      final first = ChatController(
        MultiAccountBackend('@alice:matrix.example:8448'),
      )..start();
      final second = ChatController(MultiAccountBackend('@alice:work.example'))
        ..start();
      final third = ChatController(MultiAccountBackend('@bob:matrix.example'))
        ..start();
      final accounts = [
        AccountView(id: 'a', userId: first.backend.userId, controller: first),
        AccountView(id: 'b', userId: second.backend.userId, controller: second),
        AccountView(id: 'c', userId: third.backend.userId, controller: third),
      ];
      final navigation = AccountNavigation()..updateAccounts(accounts);
      await tester.pumpWidget(
        BloatApplication(
          theme: bloatTheme(Brightness.dark),
          home: SpacesRail(controller: first, navigation: navigation),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<Text>(
              find.byKey(const ValueKey(('space-account-server', 'a'))),
            )
            .data,
        'matrix.example:8448',
      );
      expect(
        tester
            .widget<Text>(
              find.byKey(const ValueKey(('space-account-server', 'b'))),
            )
            .data,
        'work.example',
      );
      expect(
        find.byKey(const ValueKey(('space-account-server', 'c'))),
        findsNothing,
      );
      expect(findGlassTooltip(first.backend.userId), findsOneWidget);
      navigation.updateAccounts([accounts.first, accounts.last]);
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey(('space-account-server', 'a'))),
        findsNothing,
      );
      navigation.updateAccounts([accounts.first]);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey(('space-account', 'a'))), findsNothing);
      expect(
        find.byKey(const ValueKey(('space-account-server', 'a'))),
        findsNothing,
      );
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      navigation.dispose();
      await tester.runAsync(
        () => Future.wait([first.dispose(), second.dispose(), third.dispose()]),
      );
    },
  );

  testWidgets(
    'grouped and combined rows preserve sender, drafts, mute routing and Space ownership',
    (tester) async {
      tester.view.physicalSize = const Size(1180, 780);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final a = MultiAccountBackend('@alice:a.test');
      final b = MultiAccountBackend('@alice:b.test');
      final first = ChatController(a)..start();
      final second = ChatController(b)..start();
      final navigation = AccountNavigation()
        ..updateAccounts([
          AccountView(id: 'a', userId: a.userId, controller: first),
          AccountView(id: 'b', userId: b.userId, controller: second),
        ]);
      first.saveDraft(sharedRoom.id, 'Draft A');
      second.saveDraft(sharedRoom.id, 'Draft B');
      await tester.pumpWidget(
        BloatApplication(
          theme: bloatTheme(Brightness.dark),
          home: ListenableBuilder(
            listenable: navigation,
            builder: (context, _) => DesktopShell(
              controller: navigation.active!.controller!,
              navigation: navigation,
              onLogout: () async {},
              onToggleTheme: () {},
              onAppearanceChanged: (_) {},
              onAddAccount: () {},
              sidebarWidth: 280,
              usernameWidth: 144,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final rowA = find.byKey(
        ValueKey((accountId: 'a', roomId: sharedRoom.id)),
      );
      final rowB = find.byKey(
        ValueKey((accountId: 'b', roomId: sharedRoom.id)),
      );
      expect(rowA, findsOneWidget);
      expect(rowB, findsOneWidget);
      await tester.tap(rowA);
      await tester.pumpAndSettle();
      final input = find.byKey(const ValueKey('message-input'));
      expect(tester.widget<BloatTextField>(input).controller!.text, 'Draft A');
      await tester.tap(findGlassTooltip('Appearance'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Combined list'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Done'));
      await tester.pumpAndSettle();
      expect(navigation.grouped, isFalse);
      expect(rowA, findsOneWidget);
      expect(rowB, findsOneWidget);
      await tester.tap(rowB);
      await tester.pumpAndSettle();
      expect(tester.widget<BloatTextField>(input).controller!.text, 'Draft B');
      await tester.enterText(input, 'Changed B');
      await tester.tap(rowA, buttons: kSecondaryMouseButton);
      await tester.pump();
      await tester.tap(find.text('Mute conversation'));
      await tester.pumpAndSettle();
      expect(a.actions, ['mute:${sharedRoom.id}:true']);
      expect(b.actions, isEmpty);
      expect(navigation.activeAccountId, 'b');
      await tester.tap(
        find.byKey(
          ValueKey(('space', (accountId: 'a', spaceId: sharedSpace.id))),
        ),
      );
      await tester.pumpAndSettle();
      expect(rowA, findsOneWidget);
      expect(rowB, findsNothing);
      expect(navigation.activeAccountId, 'b');
      await tester.tap(find.byKey(const ValueKey('space-all')));
      await tester.pumpAndSettle();
      await tester.tap(rowA);
      await tester.pumpAndSettle();
      expect(tester.widget<BloatTextField>(input).controller!.text, 'Draft A');
      expect(second.draftFor(sharedRoom.id), 'Changed B');
      expect(find.text('Sending as ${a.userId}'), findsOneWidget);
      await tester.tap(
        findGlassTooltip('Quick switcher (${desktopShortcutLabel('K')})'),
      );
      await tester.pumpAndSettle();
      await tester.tap(
        find.descendant(
          of: find.byType(BloatDialog),
          matching: find.text(b.userId),
        ),
      );
      await tester.pumpAndSettle();
      expect(navigation.activeAccountId, 'b');
      expect(find.text('Sending as ${b.userId}'), findsOneWidget);
      second.reads.remind(sharedRoom.id);
      await tester.pumpAndSettle();
      expect(
        find.byKey(
          ValueKey(('space-unread', (accountId: 'b', spaceId: sharedSpace.id))),
        ),
        findsOneWidget,
      );
      navigation.selectAccount('a');
      navigation.selectSpace((accountId: 'b', spaceId: sharedSpace.id));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('new-conversation')));
      await tester.pump();
      expect(find.text('New conversation as ${b.userId}'), findsOneWidget);
      navigation.selectSpace((accountId: 'a', spaceId: sharedSpace.id));
      await tester.pump();
      await tester.tap(find.text('New direct message…'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('room-target')),
        '@peer:test',
      );
      await tester.tap(find.byKey(const ValueKey('room-submit')));
      await tester.pumpAndSettle();
      expect(b.actions, ['dm:@peer:test']);
      expect(a.actions, ['mute:${sharedRoom.id}:true']);
      expect(navigation.activeAccountId, 'b');
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      navigation.dispose();
      await tester.runAsync(
        () => Future.wait([first.dispose(), second.dispose()]),
      );
    },
  );

  testWidgets(
    'failed accounts offer confirmed local removal without retargeting a live account',
    (tester) async {
      tester.view.physicalSize = const Size(1180, 780);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final backend = MultiAccountBackend('@alice:a.test');
      final controller = ChatController(backend)..start();
      final live = AccountView(
        id: 'a',
        userId: backend.userId,
        controller: controller,
      );
      const failed = AccountView(
        id: 'b',
        userId: '@bob:b.test',
        error: 'Session expired',
      );
      const restoring = AccountView(
        id: 'c',
        userId: '@carol:c.test',
        restoring: true,
      );
      final navigation = AccountNavigation()
        ..updateAccounts([live, failed, restoring]);
      final removed = <String>[];
      var reject = true;
      controller.saveDraft(sharedRoom.id, 'Keep my draft');
      await tester.pumpWidget(
        BloatApplication(
          theme: bloatTheme(Brightness.dark),
          home: DesktopShell(
            controller: controller,
            navigation: navigation,
            onLogout: () async {},
            onToggleTheme: () {},
            onRemoveAccount: (id) async {
              removed.add(id);
              if (reject) throw const ChatFailure('Secure storage unavailable');
              navigation.updateAccounts([live, restoring]);
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey(('account-menu', 'b'))));
      await tester.pump();
      expect(find.text('Sign out of this account'), findsNothing);
      await tester.tap(find.text('Open account'));
      await tester.pump();
      expect(navigation.activeAccountId, 'a');
      await tester.tap(find.text('Remove saved sign-in'));
      await tester.pumpAndSettle();
      expect(
        find.textContaining('Encrypted local history will remain'),
        findsOneWidget,
      );
      expect(
        find.textContaining('does not revoke the session on the server'),
        findsOneWidget,
      );
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(removed, isEmpty);

      Future<void> removeFromFooter() async {
        await tester.tap(find.byKey(const ValueKey('account-selector')));
        await tester.pump();
        await tester.tap(
          find.text('Remove saved sign-in for ${failed.userId}'),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('Remove saved sign-in'));
        await tester.pumpAndSettle();
      }

      await removeFromFooter();
      expect(removed, ['b']);
      expect(find.text('Secure storage unavailable'), findsOneWidget);
      expect(navigation.account('b'), isNotNull);
      reject = false;
      await removeFromFooter();
      expect(removed, ['b', 'b']);
      expect(navigation.account('b'), isNull);
      expect(navigation.activeAccountId, 'a');
      expect(controller.draftFor(sharedRoom.id), 'Keep my draft');
      expect(backend.actions, isEmpty);
      await tester.tap(find.byKey(const ValueKey(('account-menu', 'c'))));
      await tester.pump();
      expect(find.text('Remove saved sign-in'), findsNothing);
      expect(find.text('Sign out of this account'), findsNothing);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      navigation.dispose();
      await tester.runAsync(controller.dispose);
    },
  );

  testWidgets(
    'a pin opened from another account\'s Room details shows that account',
    (tester) async {
      tester.view.physicalSize = const Size(1180, 780);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final a = _PinsBackend('@alice:a.test');
      final b = _PinsBackend('@alice:b.test');
      final first = ChatController(a)..start();
      final second = ChatController(b)..start();
      final navigation = AccountNavigation()
        ..updateAccounts([
          AccountView(id: 'a', userId: a.userId, controller: first),
          AccountView(id: 'b', userId: b.userId, controller: second),
        ]);
      await tester.pumpWidget(
        BloatApplication(
          theme: bloatTheme(Brightness.dark),
          // BloatApp publishes its navigation above every route.
          builder: (context, child) =>
              AccountNavigationScope(navigation: navigation, child: child!),
          home: ListenableBuilder(
            listenable: navigation,
            builder: (context, _) => DesktopShell(
              controller: navigation.active!.controller!,
              navigation: navigation,
              onLogout: () async {},
              onToggleTheme: () {},
              onAppearanceChanged: (_) {},
              onAddAccount: () {},
              sidebarWidth: 280,
              usernameWidth: 144,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(navigation.activeAccountId, 'a');
      await tester.tap(
        find.byKey(ValueKey((accountId: 'b', roomId: sharedRoom.id))),
        buttons: kSecondaryMouseButton,
      );
      await tester.pump();
      await tester.tap(find.text('Room details…'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Pinned messages'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Pinned decision'));
      await tester.pumpAndSettle();
      expect(navigation.activeAccountId, 'b');
      expect(b.focused, [(sharedRoom.id, r'$pinned')]);
      expect(a.focused, isEmpty);
      expect(find.byType(BloatDialog), findsNothing);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      navigation.dispose();
      await tester.runAsync(
        () => Future.wait([first.dispose(), second.dispose()]),
      );
    },
  );
}
