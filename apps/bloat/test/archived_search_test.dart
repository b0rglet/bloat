import 'dart:async';

import 'package:bloat/app/bloat_app.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/account_navigation.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/maintenance_backend.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/features/search/archived_message_dialog.dart';
import 'package:bloat/features/search/cached_search_dialog.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/multi_account_backend.dart';
import 'support/glass_finders.dart';

CachedMessageMatch hit(
  String body, {
  String id = r'$shared',
  String? threadRoot,
}) => CachedMessageMatch(
  roomId: sharedRoom.id,
  roomName: sharedRoom.name,
  eventId: id,
  threadRoot: threadRoot,
  senderId: '@peer:test',
  body: body,
  timestamp: DateTime(2026),
);
CachedSearchSnapshot page(List<CachedMessageMatch> rows) =>
    CachedSearchSnapshot(
      results: rows,
      scannedEvents: 100,
      scannedRooms: 1,
      complete: true,
      limited: false,
    );

class _Archive implements ArchivedHistoryBackend {
  _Archive(this.storeId, this.userId, this.body);
  @override
  final String storeId, userId;
  final String body;
  @override
  String get deviceId => 'Device-$storeId';
  final selected = <String>[];
  final requests = <String>[];
  Completer<void>? searchGate;
  bool locked = false;
  List<CachedMessageMatch>? contextRows;
  @override
  Stream<CachedSearchSnapshot> searchCachedMessages(
    String query, {
    String? roomId,
    bool oldestFirst = false,
  }) async* {
    requests.add(query);
    await searchGate?.future;
    if (locked) throw const ChatFailure('Archive key unavailable.');
    yield page([hit(body)]);
  }

  @override
  Future<void> nextCachedSearchPage(int id) async {}
  @override
  Future<List<CachedMessageMatch>> contextFor(CachedMessageMatch match) async {
    selected.add(match.eventId);
    return contextRows ??
        [hit('Neighbor of $storeId', id: r'$before'), hit(body)];
  }

  @override
  void dispose() {}
}

void main() {
  testWidgets(
    'signed-out search can open each archived copy of a shared event',
    (tester) async {
      final a = _Archive('aa', '@alice:test', 'Alice archive'),
          b = _Archive('bb', '@bob:test', 'Bob archive');
      await tester.pumpWidget(
        BloatApp(
          loadAccounts: () async => [],
          loadArchives: () async => [a, b],
        ),
      );
      await tester.pumpAndSettle();
      final launch = find.text('Search archived messages');
      await tester.ensureVisible(launch);
      await tester.tap(launch);
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('cached-search-query')),
        'archive',
      );
      await tester.pump(const Duration(milliseconds: 150));
      await tester.pumpAndSettle();
      for (final archive in [a, b]) {
        await tester.ensureVisible(find.text(archive.body));
        await tester.tap(find.text(archive.body));
        await tester.pumpAndSettle();
        expect(archive.selected, [r'$shared']);
        expect(find.textContaining('Read-only archive'), findsOneWidget);
        expect(
          find.text('Neighbor of ${archive.storeId}', findRichText: true),
          findsOneWidget,
        );
        await tester.tap(find.text('Done').last);
        await tester.pumpAndSettle();
      }
    },
  );
  testWidgets(
    'an archived thread opens with the exact selected reply on screen',
    (tester) async {
      final target = hit('The selected reply', threadRoot: r'$root');
      final archive = _Archive('a', '@alice:test', target.body)
        ..contextRows = [
          for (var i = 0; i < 20; i++)
            hit('Earlier reply $i', id: 'before-$i', threadRoot: r'$root'),
          target,
          for (var i = 0; i < 20; i++)
            hit('Later reply $i', id: 'after-$i', threadRoot: r'$root'),
        ];
      await tester.pumpWidget(
        BloatApplication(
          home: ArchivedMessageDialog(archive: archive, match: target),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Thread in ${sharedRoom.name}'), findsOneWidget);
      final row = find.byKey(const ValueKey(r'target-message-$shared'));
      expect(row, findsOneWidget);
      expect(
        tester
            .getRect(find.byType(CustomScrollView))
            .contains(tester.getCenter(row)),
        isTrue,
      );
      expect(archive.selected, [target.eventId]);
      expect(
        find.descendant(of: row, matching: find.text('Search result')),
        findsOneWidget,
      );
      await tester.tap(findGlassTooltip('Clear search highlight'));
      await tester.pumpAndSettle();
      expect(find.text('Search result'), findsNothing);
      expect(find.text('Thread in ${sharedRoom.name}'), findsOneWidget);
    },
  );
  testWidgets(
    'sign-out hands one search source to its archive and keeps the other query and offset',
    (tester) async {
      final a = MultiAccountBackend('@alice:test'),
          b = MultiAccountBackend('@bob:test');
      final ca = ChatController(a), cb = ChatController(b);
      final nav = AccountNavigation()
        ..updateAccounts([
          AccountView(id: 'a', userId: a.userId, controller: ca),
          AccountView(id: 'b', userId: b.userId, controller: cb),
        ]);
      final archive = _Archive('a', a.userId, 'Archived A')
        ..searchGate = Completer();
      await tester.pumpWidget(
        BloatApplication(
          home: CachedSearchDialog(navigation: nav, initialAllAccounts: true),
        ),
      );
      await tester.enterText(
        find.byKey(const ValueKey('cached-search-query')),
        'needle',
      );
      await tester.pump(const Duration(milliseconds: 150));
      await tester.pump();
      a.search.streams.single.add(page([hit('Live A')]));
      b.search.streams.single.add(
        page([for (var i = 0; i < 35; i++) hit('Live B $i', id: 'row-$i')]),
      );
      await tester.pumpAndSettle();
      final scroll = tester
          .widget<CustomScrollView>(find.byType(CustomScrollView))
          .controller!;
      scroll.jumpTo(120);
      await tester.pump();
      nav.updateArchives([archive]);
      nav.updateAccounts([
        AccountView(id: 'b', userId: b.userId, controller: cb),
      ]);
      await tester.pump();
      expect(b.search.streams.length, 1);
      expect(scroll.offset, 120);
      expect(archive.requests, ['needle']);
      archive.searchGate!.complete();
      await tester.pumpAndSettle();
      expect(scroll.offset, 120);
      scroll.jumpTo(0);
      await tester.pumpAndSettle();
      expect(find.text('Archived A'), findsOneWidget);
      expect(find.text('Live A'), findsNothing);
      await tester.pumpWidget(const SizedBox());
      nav.dispose();
      await tester.runAsync(ca.dispose);
      await tester.runAsync(cb.dispose);
    },
  );
  testWidgets('a locked archive reports failure and can be searched again', (
    tester,
  ) async {
    final a = _Archive('a', '@a:test', 'Found after unlock')..locked = true;
    final nav = AccountNavigation()..updateArchives([a]);
    await tester.pumpWidget(
      BloatApplication(
        home: CachedSearchDialog(navigation: nav, initialAllAccounts: true),
      ),
    );
    await tester.enterText(
      find.byKey(const ValueKey('cached-search-query')),
      'find',
    );
    await tester.pump(const Duration(milliseconds: 150));
    await tester.pumpAndSettle();
    expect(find.textContaining('Archive key unavailable.'), findsOneWidget);
    a.locked = false;
    await tester.tap(find.text('Retry search'));
    await tester.pump(const Duration(milliseconds: 150));
    await tester.pumpAndSettle();
    expect(find.text('Found after unlock'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    nav.dispose();
  });
}
