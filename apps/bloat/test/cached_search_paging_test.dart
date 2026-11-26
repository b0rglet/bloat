import 'dart:async';

import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/appearance.dart';
import 'package:bloat/core/account_navigation.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/maintenance_backend.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/features/search/cached_search_dialog.dart';
import 'package:bloat/features/search/combined_search_results.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glass/glass.dart';

import 'support/multi_account_backend.dart';

class _MultiPaged extends MultiAccountBackend
    implements PagedCachedSearchBackend {
  _MultiPaged(super.accountUser);
  final requests = <int>[];
  @override
  Future<void> nextCachedSearchPage(int searchId) async =>
      requests.add(searchId);
}

class _PagedSearch implements PagedCachedSearchBackend {
  final stream = StreamController<CachedSearchSnapshot>();
  final requests = <int>[];
  @override
  Stream<CachedSearchSnapshot> searchCachedMessages(
    String query, {
    String? roomId,
    bool oldestFirst = false,
  }) => stream.stream;
  @override
  Future<void> nextCachedSearchPage(int searchId) async {
    requests.add(searchId);
  }
}

class _ThreadSearch extends _PagedSearch implements ThreadCachedSearchBackend {
  final scopes = <(String, String, String, bool)>[];
  @override
  Stream<CachedSearchSnapshot> searchCachedThread(
    String query,
    String room,
    String root, {
    bool oldestFirst = false,
  }) {
    scopes.add((query, room, root, oldestFirst));
    return stream.stream;
  }

  @override
  Stream<CachedSearchSnapshot> searchCachedMessages(
    String query, {
    String? roomId,
    bool oldestFirst = false,
  }) => throw StateError('A thread search must pass its scope to the backend.');
}

CachedSearchSnapshot _page(
  int page,
  String body, {
  bool more = true,
  bool invalidated = false,
}) => CachedSearchSnapshot(
  results: invalidated
      ? []
      : [
          CachedMessageMatch(
            roomId: '!r:test',
            roomName: 'Room',
            eventId: '\$page$page',
            senderId: '@peer:test',
            body: body,
            timestamp: DateTime(2026).subtract(Duration(days: page)),
          ),
        ],
  scannedEvents: 365250,
  scannedRooms: 1,
  complete: true,
  limited: more,
  searchId: 9,
  page: page,
  invalidated: invalidated,
);
void main() {
  test('combined results retain device ownership, ordering and the last nonempty page boundary', () {
    final results = CombinedSearchResults();
    final first = _page(0, 'Shared message');
    results.update('device-b', first);
    results.update('device-a', first);
    final visible = results.visible(100);
    expect(visible.owners, ['device-a', 'device-b']);
    expect(visible.matches, [first.results.single, first.results.single]);
    results.update(
      'device-c',
      const CachedSearchSnapshot(
        results: [],
        scannedEvents: 1024,
        scannedRooms: 1,
        pendingEvents: 1024,
        complete: false,
        limited: false,
        searchId: 8,
      ),
    );
    expect(identical(results.visible(100).matches, visible.matches), isTrue);
    results.update(
      'device-b',
      const CachedSearchSnapshot(
        results: [],
        scannedEvents: 3000,
        scannedRooms: 1,
        complete: true,
        limited: true,
        searchId: 9,
        page: 1,
      ),
    );
    expect(
      results.entries.firstWhere((e) => e.key == 'device-b').value.tail,
      first.results.single,
    );
    results.update('device-b', _page(2, 'Older'));
    results.update('device-b', _page(1, 'Superseded page'));
    expect(results.visible(100).matches.map((m) => m.body), [
      'Shared message',
      'Shared message',
      'Older',
    ]);
    results.remove('device-a');
    expect(results.visible(100).owners, ['device-b', 'device-b']);
    results.update('device-b', _page(0, 'Replacement'));
    expect(results.visible(100).matches.single.body, 'Replacement');
  });
  test(
    'oldest-first combined results use ascending dates across device pages',
    () {
      final combined = CombinedSearchResults(oldestFirst: true);
      combined.update('b', _page(0, 'Newer'));
      combined.update('a', _page(1, 'Older'));
      combined.update('c', _page(2, 'Oldest'));
      expect(combined.visible(2).matches.map((v) => v.body), [
        'Oldest',
        'Older',
      ]);
      expect(combined.visible(2).owners, ['c', 'a']);
    },
  );
  test('long excerpts contain late matches without breaking Unicode', () {
    final body = '${'😀 ' * 500}the important needle${' tail' * 100}';
    final snippet = searchMatchExcerpt(body, 'needle');
    expect(snippet, contains('the important needle'));
    expect(snippet.startsWith('…'), isTrue);
    expect(snippet.runes, isNot(contains(0xfffd)));
  });
  test(
    'excerpt offsets follow Unicode case expansion and collapsed whitespace',
    () {
      final longPrefix = 'İ😀 line\n' * 200;
      final longTail = ' more detail' * 100;
      final expanded = searchMatchExcerpt(
        '${longPrefix}MiXeD NeEdLe$longTail',
        'mixed needle',
      );
      expect(expanded, contains('MiXeD NeEdLe'));
      expect(expanded.runes, isNot(contains(0xfffd)));
      final normalized = searchMatchExcerpt(
        '${longPrefix}two\n   words$longTail',
        'two words',
      );
      expect(normalized, contains('two words'));
      expect(normalized, isNot(contains('\n')));
      final spaces = ' ' * 1000;
      expect(searchMatchExcerpt('start${spaces}end', 'end'), 'start end');
      final repeated = searchMatchExcerpt(
        'FiRsT${' after' * 200} first',
        'first',
      );
      expect(repeated, startsWith('FiRsT'));
    },
  );
  testWidgets(
    'a long iOS result list scrolls inside the sheet with the query in place',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(390, 450);
      addTearDown(tester.view.reset);
      final backend = _PagedSearch();
      await tester.pumpWidget(
        BloatApplication(
          home: Align(
            alignment: Alignment.bottomCenter,
            child: CachedSearchDialog(
              backend: backend,
              room: const ChatRoom(id: '!r:test', name: 'Room'),
              conversationOnly: true,
            ),
          ),
        ),
      );
      final query = find.byKey(const ValueKey('cached-search-query'));
      await tester.enterText(query, 'needle');
      await tester.pump(const Duration(milliseconds: 200));
      final editor = tester.state<EditableTextState>(find.byType(EditableText));
      backend.stream.add(
        CachedSearchSnapshot(
          results: List.generate(
            100,
            (index) => _page(index, 'Needle $index').results.single,
          ),
          scannedRooms: 1,
          scannedEvents: 100,
          complete: true,
          limited: false,
        ),
      );
      await tester.pumpAndSettle();
      final last = find.text('Needle 99');
      expect(last, findsNothing);
      final field = tester.getRect(query);
      expect(
        tester.state<EditableTextState>(find.byType(EditableText)),
        same(editor),
      );
      expect(editor.widget.focusNode.hasFocus, isTrue);
      final scroll = tester
          .widget<CustomScrollView>(find.byType(CustomScrollView))
          .controller!;
      expect(scroll.position.maxScrollExtent, greaterThan(0));
      scroll.jumpTo(scroll.position.maxScrollExtent);
      await tester.pumpAndSettle();
      expect(last.hitTestable(), findsOneWidget);
      expect(tester.getRect(query), field);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      unawaited(backend.stream.close());
      await tester.pump();
    },
    variant: TargetPlatformVariant.only(TargetPlatform.iOS),
  );

  testWidgets(
    'passes thread scope to the index before requesting any result pages',
    (tester) async {
      final backend = _ThreadSearch();
      await tester.pumpWidget(
        BloatApplication(
          home: CachedSearchDialog(
            backend: backend,
            room: const ChatRoom(id: '!r:test', name: 'Room'),
            threadRoot: r'$page0',
            conversationOnly: true,
          ),
        ),
      );
      await tester.enterText(
        find.byKey(const ValueKey('cached-search-query')),
        'needle',
      );
      await tester.pump(const Duration(milliseconds: 250));
      expect(backend.scopes, [('needle', '!r:test', r'$page0', false)]);
      backend.stream.add(_page(0, 'thread needle', more: false));
      await tester.pumpAndSettle();
      expect(find.text('thread needle'), findsOneWidget);
      expect(backend.requests, isEmpty);
      await tester.pumpWidget(const SizedBox());
      unawaited(backend.stream.close());
      await tester.pump();
    },
  );

  testWidgets('a thread search continues past unrelated room hits', (
    tester,
  ) async {
    final backend = _PagedSearch();
    await tester.pumpWidget(
      BloatApplication(
        home: CachedSearchDialog(
          backend: backend,
          room: const ChatRoom(id: '!r:test', name: 'Room'),
          threadRoot: r'$page2',
          conversationOnly: true,
        ),
      ),
    );
    await tester.enterText(
      find.byKey(const ValueKey('cached-search-query')),
      'needle',
    );
    await tester.pump(const Duration(milliseconds: 200));
    backend.stream.add(_page(0, 'room needle'));
    await tester.pump();
    await tester.pump();
    expect(backend.requests, [9]);
    expect(find.text('room needle'), findsNothing);
    backend.stream.add(_page(1, 'another room needle'));
    await tester.pump();
    await tester.pump();
    expect(backend.requests, [9, 9]);
    backend.stream.add(_page(2, 'thread original needle', more: false));
    await tester.pump();
    await tester.pump();
    expect(find.text('thread original needle'), findsOneWidget);
    expect(find.text('1 match'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    unawaited(backend.stream.close());
    await tester.pump();
  });

  testWidgets(
    'a late multiline match remains visible in a narrow three-line preview',
    (tester) async {
      final body = '${'x\n' * 200}needle${' trailing context' * 40}';
      final snippet = searchMatchExcerpt(body, 'needle');
      final start = snippet.indexOf('needle');
      expect(start, greaterThanOrEqualTo(0));
      final painter = TextPainter(
        text: TextSpan(text: snippet, style: const TextStyle(fontSize: 14)),
        textDirection: TextDirection.ltr,
        maxLines: 3,
        ellipsis: '…',
      )..layout(maxWidth: 220);
      expect(
        painter.getBoxesForSelection(
          TextSelection(baseOffset: start, extentOffset: start + 6),
        ),
        isNotEmpty,
      );
      painter.dispose();
      expect(body, contains('\n')); // The stored/source body is untouched.
    },
  );
  testWidgets(
    'pages append without replacing rows and redactions clear stale text',
    (tester) async {
      tester.view.physicalSize = const Size(900, 750);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final backend = _PagedSearch();
      await tester.pumpWidget(
        GlassTheme(
          data: bloatGlassTheme(const AppearancePreferences()),
          child: BloatApplication(
            theme: bloatTheme(Brightness.dark),
            home: CupertinoPageScaffold(
              child: CachedSearchDialog(
                backend: backend,
                room: const ChatRoom(id: '!r:test', name: 'Room'),
              ),
            ),
          ),
        ),
      );
      await tester.enterText(
        find.byKey(const ValueKey('cached-search-query')),
        'needle',
      );
      await tester.pump(const Duration(milliseconds: 250));
      backend.stream.add(
        const CachedSearchSnapshot(
          results: [],
          scannedEvents: 1024,
          scannedRooms: 1,
          complete: false,
          limited: false,
          searchId: 9,
          pendingEvents: 364226,
        ),
      );
      await tester.pump();
      expect(
        find.textContaining('364226 stored changes remaining'),
        findsOneWidget,
      );
      expect(find.text('No matches in cached messages'), findsNothing);
      final firstPage = _page(0, 'First needle');
      backend.stream.add(firstPage);
      await tester.pump();
      final first = find.text('First needle');
      final offset = tester.getTopLeft(first);
      await tester.tap(find.byKey(const ValueKey('cached-search-load-more')));
      await tester.pump();
      expect(backend.requests, [9]);
      expect(first, findsOneWidget);
      final secondPage = _page(1, 'Second needle');
      backend.stream.add(secondPage);
      await tester.pump();
      expect(first, findsOneWidget);
      expect(find.text('Second needle'), findsOneWidget);
      expect(tester.getTopLeft(first), offset);
      await tester.tap(find.byKey(const ValueKey('cached-search-load-more')));
      backend.stream.add(_page(2, 'Third needle', more: false));
      await tester.pump();
      expect(find.textContaining('3 matches loaded'), findsOneWidget);
      expect(firstPage.results.single.body, 'First needle');
      expect(secondPage.results.single.body, 'Second needle');
      backend.stream.add(_page(2, '', more: false, invalidated: true));
      // An idle view needs a frame after the asynchronous stream event has
      // scheduled its rebuild; the first pump only delivers that event.
      await tester.pump();
      await tester.pump();
      expect(first, findsNothing);
      expect(find.text('Second needle'), findsNothing);
      expect(find.textContaining('Message history changed'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      unawaited(backend.stream.close());
      await tester.pump();
      expect(tester.takeException(), isNull);
    },
  );
  testWidgets(
    'scrolling to the end automatically requests the next result page',
    (tester) async {
      final backend = _PagedSearch();
      await tester.pumpWidget(
        BloatApplication(home: CachedSearchDialog(backend: backend)),
      );
      await tester.enterText(
        find.byKey(const ValueKey('cached-search-query')),
        'needle',
      );
      await tester.pump(const Duration(milliseconds: 200));
      backend.stream.add(
        CachedSearchSnapshot(
          results: List.generate(
            100,
            (i) => CachedMessageMatch(
              roomId: '!r:test',
              roomName: 'Room',
              eventId: 'hit$i',
              senderId: '@a:test',
              body: 'needle $i',
              timestamp: DateTime(2026),
            ),
          ),
          scannedEvents: 100001,
          scannedRooms: 1,
          complete: true,
          limited: true,
          searchId: 9,
        ),
      );
      await tester.pumpAndSettle();
      expect(backend.requests, isEmpty);
      final scroll = tester
          .widget<CustomScrollView>(find.byType(CustomScrollView))
          .controller!;
      scroll.jumpTo(scroll.position.maxScrollExtent);
      await tester.pump();
      await tester.pump();
      expect(backend.requests, [9]);
      backend.stream.add(_page(1, 'Last needle', more: false));
      await tester.pump();
      await tester.pumpWidget(const SizedBox());
      unawaited(backend.stream.close());
      await tester.pump();
    },
  );
  for (final ending in [
    'invalidation',
    'error',
    'done',
    'initialDone',
    'removed',
    'unknownTime',
  ]) {
    testWidgets(
      'ready accounts publish immediately and preserve combined paging after $ending',
      (tester) async {
        tester.view.physicalSize = const Size(900, 750);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final a = _MultiPaged('@alice:a.test'),
            b = _MultiPaged('@alice:b.test');
        final first = ChatController(a)..start(),
            second = ChatController(b)..start();
        final navigation = AccountNavigation()
          ..updateAccounts([
            AccountView(id: 'a', userId: a.userId, controller: first),
            AccountView(id: 'b', userId: b.userId, controller: second),
          ]);
        await tester.pumpWidget(
          GlassTheme(
            data: bloatGlassTheme(const AppearancePreferences()),
            child: BloatApplication(
              theme: bloatTheme(Brightness.dark),
              home: CupertinoPageScaffold(
                child: CachedSearchDialog(
                  backend: a,
                  navigation: navigation,
                  accountId: 'a',
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.byKey(const ValueKey('search-account')));
        await tester.pump();
        await tester.tap(find.text('All accounts'));
        await tester.enterText(
          find.byKey(const ValueKey('cached-search-query')),
          'needle',
        );
        await tester.pump(const Duration(milliseconds: 250));
        CachedSearchSnapshot page(String account, int start) =>
            CachedSearchSnapshot(
              results: List.generate(
                100,
                (index) => CachedMessageMatch(
                  roomId: '!r:test',
                  roomName: 'Room',
                  eventId: '\$$account$index',
                  senderId: '@peer:test',
                  body: '$account needle $index',
                  timestamp: ending == 'unknownTime' && account == 'A'
                      ? DateTime.fromMillisecondsSinceEpoch(0)
                      : DateTime(2026)
                            .subtract(Duration(seconds: start + index)),
                  timestampKnown: ending != 'unknownTime' || account != 'A',
                  sortTimestampMs: ending == 'unknownTime' && account == 'A'
                      ? 9007199254740000 - index
                      : null,
                  orderKey: 10000 - start - index,
                ),
              ),
              scannedEvents: 1000,
              scannedRooms: 1,
              complete: true,
              limited: true,
              searchId: 9,
            );
        a.search.streams.last.add(page('A', 0));
        await tester.pump();
        expect(find.text('A needle 0'), findsOneWidget);
        expect(find.textContaining('matches so far'), findsOneWidget);
        if (ending == 'removed') {
          final oldStream = a.search.streams.last;
          navigation.updateAccounts([
            AccountView(id: 'b', userId: b.userId, controller: second),
          ]);
          await tester.pump();
          expect(find.text('A needle 0'), findsNothing);
          oldStream.add(page('A', 0));
          await tester.pump(const Duration(milliseconds: 150));
          expect(find.text('A needle 0'), findsNothing);
          b.search.streams.last.add(page('B', 0));
          await tester.pump();
          expect(find.text('B needle 0'), findsOneWidget);
        } else if (ending == 'initialDone') {
          b.search.streams.last.add(
            const CachedSearchSnapshot(
              results: [],
              scannedEvents: 1024,
              scannedRooms: 1,
              complete: false,
              limited: false,
              searchId: 9,
              pendingEvents: 2048,
            ),
          );
          await tester.pump();
          expect(find.text('A needle 0'), findsOneWidget);
          unawaited(b.search.streams.last.close());
          await tester.pump();
          expect(find.text('A needle 0'), findsOneWidget);
          expect(
            find.textContaining('Search ended before results arrived'),
            findsOneWidget,
          );
        } else {
          b.search.streams.last.add(
            page('B', ending == 'invalidation' ? 0 : 1000),
          );
          await tester.pump();
          expect(find.text('A needle 0'), findsOneWidget);
          expect(a.requests, isEmpty);
          expect(b.requests, isEmpty);
          await tester.scrollUntilVisible(
            find.byKey(const ValueKey('cached-search-load-more')),
            500,
            scrollable: find.descendant(
              of: find.byType(CustomScrollView),
              matching: find.byType(Scrollable),
            ),
          );
          await tester.pump();
          expect(a.requests, [9]);
          expect(b.requests, isEmpty);
          if (ending == 'invalidation') {
            final stale = b.search.streams.last;
            stale.add(_page(0, '', invalidated: true));
            await tester.pump();
            expect(stale.hasListener, isFalse);
            final scroll = tester
                .widget<CustomScrollView>(find.byType(CustomScrollView))
                .controller!;
            scroll.jumpTo(0);
            await tester.pump();
            expect(find.text('A needle 0'), findsOneWidget);
            expect(find.text('B needle 0'), findsNothing);
            stale.add(_page(1, 'obsolete needle'));
            a.search.streams.last.add(
              _page(1, 'Valid continuation', more: false),
            );
            await tester.pump();
            expect(find.text('obsolete needle'), findsNothing);
            expect(find.text('A needle 0'), findsOneWidget);
            expect(
              find.textContaining('Message history changed'),
              findsOneWidget,
            );
            await tester.tap(find.text('Retry search'));
            await tester.pump();
            expect(a.search.streams.length, 1);
            expect(a.requests, [9]);
            expect(b.search.streams.length, 2);
            b.search.streams.last.add(_page(0, 'Fresh B result', more: false));
            await tester.pump();
            expect(find.text('Fresh B result'), findsOneWidget);
            expect(find.text('A needle 0'), findsOneWidget);
            expect(
              find.textContaining('Message history changed'),
              findsNothing,
            );
          } else {
            if (ending == 'error') {
              a.search.streams.last.addError(
                const ChatFailure('Next page failed'),
              );
            } else {
              unawaited(a.search.streams.last.close());
            }
            await tester.pump();
            expect(find.text('Loading matches…'), findsNothing);
            final scroll = tester
                .widget<CustomScrollView>(find.byType(CustomScrollView))
                .controller!;
            scroll.jumpTo(0);
            await tester.pump();
            expect(
              find.textContaining(
                ending == 'error'
                    ? 'Next page failed'
                    : 'Search ended before the next page',
              ),
              findsOneWidget,
            );
          }
        }
        await tester.pumpWidget(const SizedBox());
        await tester.pump();
        navigation.dispose();
        await tester.runAsync(
          () => Future.wait([first.dispose(), second.dispose()]),
        );
        for (final stream in [...a.search.streams, ...b.search.streams]) {
          unawaited(stream.close());
        }
        expect(tester.takeException(), isNull);
      },
    );
  }
  testWidgets(
    'an empty filtered page can continue before reporting no matches',
    (tester) async {
      final account = _MultiPaged('@alice:test');
      final controller = ChatController(account);
      final navigation = AccountNavigation()
        ..updateAccounts([
          AccountView(id: 'a', userId: account.userId, controller: controller),
        ]);
      await tester.pumpWidget(
        BloatApplication(
          home: CachedSearchDialog(
            navigation: navigation,
            initialAllAccounts: true,
          ),
        ),
      );
      await tester.enterText(
        find.byKey(const ValueKey('cached-search-query')),
        'needle',
      );
      await tester.pump(const Duration(milliseconds: 150));
      final source = account.search.streams.single;
      source.add(
        const CachedSearchSnapshot(
          results: [],
          scannedEvents: 1000,
          scannedRooms: 1,
          complete: true,
          limited: true,
          page: 0,
          searchId: 9,
        ),
      );
      await tester.pump();
      expect(account.requests, [9]);
      expect(find.textContaining('No matches'), findsNothing);
      source.add(_page(1, 'Retained match', more: false));
      await tester.pumpAndSettle();
      expect(find.text('Retained match'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      navigation.dispose();
      await tester.runAsync(controller.dispose);
      unawaited(source.close());
    },
  );
  for (final ending in ['error', 'done']) {
    testWidgets('single-account page $ending clears the loading state', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(900, 750);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final backend = _PagedSearch();
      await tester.pumpWidget(
        GlassTheme(
          data: bloatGlassTheme(const AppearancePreferences()),
          child: BloatApplication(
            theme: bloatTheme(Brightness.dark),
            home: CupertinoPageScaffold(
              child: CachedSearchDialog(backend: backend),
            ),
          ),
        ),
      );
      await tester.enterText(
        find.byKey(const ValueKey('cached-search-query')),
        'needle',
      );
      await tester.pump(const Duration(milliseconds: 250));
      backend.stream.add(_page(0, 'Existing needle'));
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('cached-search-load-more')));
      await tester.pump();
      expect(backend.requests, [9]);
      if (ending == 'error') {
        backend.stream.addError(const ChatFailure('Next page failed'));
        unawaited(backend.stream.close());
      } else {
        unawaited(backend.stream.close());
      }
      await tester.pump();
      expect(find.text('Loading matches…'), findsNothing);
      expect(find.text('Existing needle'), findsOneWidget);
      expect(
        find.textContaining(
          ending == 'error'
              ? 'Next page failed'
              : 'Search ended before the next page',
        ),
        findsOneWidget,
      );
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      unawaited(backend.stream.close());
      expect(tester.takeException(), isNull);
    });
  }
}
