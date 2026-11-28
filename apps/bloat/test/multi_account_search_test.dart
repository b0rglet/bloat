import 'dart:async';

import 'package:bloat/app/bloat_app.dart';
import 'package:bloat/app/desktop_shell.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/app/glass_widgets.dart';
import 'package:bloat/core/account_navigation.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/maintenance_backend.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/features/search/cached_search_dialog.dart';
import 'package:bloat/platform/desktop_shortcuts.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/glass_finders.dart';
import 'support/multi_account_backend.dart';
import 'support/generic_platform.dart';

CachedSearchSnapshot result(String body) => CachedSearchSnapshot(
  results: [
    CachedMessageMatch(
      roomId: sharedRoom.id,
      roomName: sharedRoom.name,
      eventId: r'$same',
      senderId: '@peer:test',
      body: body,
      timestamp: DateTime(2026),
    ),
  ],
  scannedEvents: 10,
  scannedRooms: 1,
  complete: true,
  limited: false,
);

void main() {
  useGenericPlatform();
  for (final multiple in [false, true]) {
    genericTestWidgets(
      'toolbar search preserves its room scope and opens ${multiple ? 'another account' : 'a single account'} result',
      (tester) async {
        tester.view.physicalSize = const Size(1100, 850);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final a = MultiAccountBackend('@alice:a.test');
        final b = multiple ? MultiAccountBackend('@alice:b.test') : null;
        final backends = [a, ?b];
        addTearDown(() async {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pumpAndSettle();
          for (final backend in backends) {
            for (final stream in backend.search.streams) {
              unawaited(stream.close());
            }
          }
        });
        await tester.pumpWidget(BloatApp(initialBackends: backends));
        await tester.pumpAndSettle();
        final navigation = tester
            .widget<DesktopShell>(find.byType(DesktopShell))
            .navigation!;
        await navigation.openRoom((accountId: a.userId, roomId: sharedRoom.id));
        await tester.pumpAndSettle();
        await tester.tap(
          findGlassTooltip('Search messages (${desktopShortcutLabel('F')})'),
        );
        await tester.pumpAndSettle();
        final accountSelector = find.byKey(const ValueKey('search-account'));
        expect(accountSelector, multiple ? findsOneWidget : findsNothing);
        await tester.enterText(
          find.byKey(const ValueKey('cached-search-query')),
          'apricot',
        );
        await tester.pump(const Duration(milliseconds: 250));
        expect(a.search.calls.single, (query: 'apricot', room: sharedRoom.id));
        expect(b?.search.calls ?? [], isEmpty);
        if (multiple) {
          await tester.tap(accountSelector);
          await tester.pump();
          await tester.tap(find.text('All accounts'));
        } else {
          await tester.tap(find.text('All rooms'));
        }
        await tester.pump(const Duration(milliseconds: 250));
        expect(a.search.calls.last, (query: 'apricot', room: null));
        a.search.streams.last.add(result('A toolbar result'));
        if (b != null) {
          expect(b.search.calls.single, (query: 'apricot', room: null));
          b.search.streams.last.add(result('B toolbar result'));
        }
        await tester.pumpAndSettle();
        await tester.tap(
          find.text(multiple ? 'B toolbar result' : 'A toolbar result'),
        );
        await tester.pumpAndSettle();
        final selected = b ?? a;
        expect(navigation.activeAccountId, selected.userId);
        expect(selected.focused, [(sharedRoom.id, r'$same')]);
        if (multiple) expect(a.focused, isEmpty);
        expect(tester.takeException(), isNull);
      },
    );
  }

  genericTestWidgets('toolbar search result reactivates its original account', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1100, 850);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final a = MultiAccountBackend('@alice:a.test');
    final b = MultiAccountBackend('@alice:b.test');
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
      for (final stream in a.search.streams) {
        unawaited(stream.close());
      }
    });
    await tester.pumpWidget(BloatApp(initialBackends: [a, b]));
    await tester.pumpAndSettle();
    final navigation = tester
        .widget<DesktopShell>(find.byType(DesktopShell))
        .navigation!;
    await navigation.openRoom((accountId: a.userId, roomId: sharedRoom.id));
    await tester.pumpAndSettle();
    await tester.tap(
      findGlassTooltip('Search messages (${desktopShortcutLabel('F')})'),
    );
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('cached-search-query')),
      'apricot',
    );
    await tester.pump(const Duration(milliseconds: 250));
    a.search.streams.last.add(result('A toolbar result'));
    navigation.selectAccount(b.userId, userInitiated: false);
    await tester.pumpAndSettle();
    expect(navigation.activeAccountId, b.userId);
    await tester.tap(find.text('A toolbar result'));
    await tester.pumpAndSettle();
    expect(navigation.activeAccountId, a.userId);
    expect(a.focused, [(sharedRoom.id, r'$same')]);
    expect(b.focused, isEmpty);
    expect(tester.takeException(), isNull);
  });

  genericTestWidgets(
    'all-account searches retain owner, partial errors and cancellation',
    (tester) async {
      tester.view.physicalSize = const Size(1100, 850);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final a = MultiAccountBackend('@alice:a.test');
      final b = MultiAccountBackend('@alice:b.test');
      final first = ChatController(a)..start(),
          second = ChatController(b)..start();
      final navigation = AccountNavigation()
        ..updateAccounts([
          AccountView(id: 'a', userId: a.userId, controller: first),
          AccountView(id: 'b', userId: b.userId, controller: second),
        ]);
      await tester.pumpWidget(
        BloatApplication(
          theme: bloatTheme(Brightness.dark),
          home: Builder(
            builder: (context) => BloatButton(
              onPressed: () => unawaited(
                showCachedSearch(context, first, navigation: navigation),
              ),
              child: const Text('Search fixture'),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.tap(find.text('Search fixture'));
      await tester.pumpAndSettle();
      final query = find.byKey(const ValueKey('cached-search-query'));
      await tester.enterText(query, 'apricot');
      await tester.pump(const Duration(milliseconds: 250));
      expect(a.search.calls, hasLength(1));
      expect(b.search.calls, isEmpty);
      await tester.tap(find.byKey(const ValueKey('search-account')));
      await tester.pump();
      await tester.tap(find.text('All accounts'));
      await tester.pump(const Duration(milliseconds: 250));
      expect(a.search.cancelled, 1);
      expect(a.search.calls, hasLength(2));
      expect(b.search.calls, hasLength(1));
      a.search.streams.last.add(result('Result from A'));
      b.search.streams.last.addError(const ChatFailure('B search unavailable'));
      await tester.pump();
      expect(find.text('Result from A'), findsOneWidget);
      expect(find.textContaining('B search unavailable'), findsOneWidget);
      b.search.streams.last.add(result('Result from B'));
      await tester.pump();
      expect(find.text('Result from B'), findsOneWidget);
      expect(find.textContaining('B search unavailable'), findsNothing);
      await tester.enterText(query, 'pear');
      await tester.pump(const Duration(milliseconds: 250));
      expect(a.search.cancelled, 2);
      expect(b.search.cancelled, 1);
      expect(find.text('Result from A'), findsNothing);
      a.search.streams[a.search.streams.length - 2].add(
        result('Obsolete result'),
      );
      a.search.streams.last.add(result('A pear'));
      b.search.streams.last.add(result('B pear'));
      await tester.pump();
      expect(find.text('Obsolete result'), findsNothing);
      await tester.tap(find.text('B pear'));
      await tester.pumpAndSettle();
      expect(navigation.activeAccountId, 'b');
      expect(b.focused, [(sharedRoom.id, r'$same')]);
      expect(a.focused, isEmpty);
      expect(a.search.cancelled, 3);
      expect(b.search.cancelled, 2);
      await tester.pumpWidget(const SizedBox.shrink());
      navigation.dispose();
      await tester.runAsync(
        () => Future.wait([first.dispose(), second.dispose()]),
      );
      for (final stream in [...a.search.streams, ...b.search.streams]) {
        unawaited(stream.close());
      }
    },
  );
}
