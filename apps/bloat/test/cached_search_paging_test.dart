import 'dart:async';

import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/appearance.dart';
import 'package:bloat/core/account_navigation.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/maintenance_backend.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/features/search/cached_search_dialog.dart';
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
  }) => stream.stream;
  @override
  Future<void> nextCachedSearchPage(int searchId) async {
    requests.add(searchId);
  }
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
      backend.stream.add(_page(0, 'First needle'));
      await tester.pump();
      final first = find.text('First needle');
      final offset = tester.getTopLeft(first);
      await tester.tap(find.byKey(const ValueKey('cached-search-load-more')));
      await tester.pump();
      expect(backend.requests, [9]);
      expect(first, findsOneWidget);
      backend.stream.add(_page(1, 'Second needle', more: false));
      await tester.pump();
      expect(first, findsOneWidget);
      expect(find.text('Second needle'), findsOneWidget);
      expect(tester.getTopLeft(first), offset);
      backend.stream.add(_page(1, '', more: false, invalidated: true));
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
          b.search.streams.last.add(page('B', 1000));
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
          await tester.tap(
            find.byKey(const ValueKey('cached-search-load-more')),
          );
          await tester.pump();
          expect(a.requests, [9]);
          expect(b.requests, isEmpty);
          if (ending == 'invalidation') {
            b.search.streams.last.add(_page(0, '', invalidated: true));
            await tester.pump();
            a.search.streams.last.add(_page(1, 'obsolete needle'));
            await tester.pump();
            expect(find.text('obsolete needle'), findsNothing);
            expect(
              find.textContaining('Message history changed'),
              findsOneWidget,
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
