import 'dart:async';

import 'package:bloat/core/appearance.dart';
import 'package:bloat/core/account_navigation.dart';
import 'package:bloat/core/maintenance_backend.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/features/search/cached_search_dialog.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glass/glass.dart';

class SearchFake implements CachedSearchBackend {
  final calls = <({String query, String? room})>[];
  final streams = <StreamController<CachedSearchSnapshot>>[];
  int cancelled = 0;
  final orders = <bool>[];
  Object? failure;
  @override
  Stream<CachedSearchSnapshot> searchCachedMessages(
    String query, {
    String? roomId,
    bool oldestFirst = false,
  }) {
    orders.add(oldestFirst);
    calls.add((query: query, room: roomId));
    if (failure case final error?) throw error;
    final stream = StreamController<CachedSearchSnapshot>(
      onCancel: () => cancelled++,
    );
    streams.add(stream);
    return stream.stream;
  }
}

void main() {
  Future<SearchFake> open(WidgetTester tester, {SearchFake? source}) async {
    tester.view.physicalSize = const Size(900, 750);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final backend = source ?? SearchFake();
    await tester.pumpWidget(
      GlassTheme(
        data: bloatGlassTheme(const AppearancePreferences()),
        child: BloatApplication(
          theme: bloatTheme(Brightness.dark),
          home: CupertinoPageScaffold(
            child: CachedSearchDialog(
              backend: backend,
              room: const ChatRoom(id: '!room:test', name: 'General'),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      for (final stream in backend.streams) {
        unawaited(stream.close());
      }
    });
    return backend;
  }

  testWidgets(
    'discarding unreadable archived credentials requires confirmation',
    (tester) async {
      final navigation = AccountNavigation();
      var discarded = false;
      navigation.discardDamagedArchives = () async {
        discarded = true;
      };
      navigation.updateArchives([], error: 'Unreadable sign-in backup');
      await tester.pumpWidget(
        BloatApplication(
          home: CachedSearchDialog(
            navigation: navigation,
            initialAllAccounts: true,
          ),
        ),
      );
      final action = find.text('Delete unreadable sign-in backups…');
      await tester.ensureVisible(action);
      await tester.tap(action);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(discarded, isFalse);
      await tester.tap(action);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Delete backups'));
      await tester.pumpAndSettle();
      expect(discarded, isTrue);
      await tester.pumpWidget(const SizedBox());
      navigation.dispose();
    },
  );

  testWidgets('changing date order restarts the query at the index', (
    tester,
  ) async {
    final backend = await open(tester);
    await tester.enterText(
      find.byKey(const ValueKey('cached-search-query')),
      'apricot',
    );
    await tester.pump(const Duration(milliseconds: 150));
    backend.streams.single.add(
      const CachedSearchSnapshot(
        results: [],
        scannedEvents: 20,
        scannedRooms: 1,
        complete: true,
        limited: false,
      ),
    );
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('search-order')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Oldest first').last);
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump();
    expect(backend.orders, [false, true]);
    expect(backend.calls.last.room, '!room:test');
    expect(backend.cancelled, 1);
  });
  testWidgets(
    'query debounces, scopes to room, cancels stale search and clears its results',
    (tester) async {
      final backend = await open(tester);
      final input = find.byKey(const ValueKey('cached-search-query'));
      await tester.enterText(input, 'a');
      await tester.pump(const Duration(milliseconds: 300));
      expect(backend.calls, isEmpty);
      await tester.enterText(input, 'apricot');
      await tester.pump(const Duration(milliseconds: 99));
      expect(backend.calls, isEmpty);
      await tester.pump(const Duration(milliseconds: 1));
      expect(backend.calls.single, (query: 'apricot', room: '!room:test'));
      backend.streams.last.add(
        CachedSearchSnapshot(
          results: [
            CachedMessageMatch(
              roomId: '!room:test',
              roomName: 'General',
              eventId: r'$one',
              senderId: '@a:test',
              body: 'An apricot',
              timestamp: DateTime(2026, 1, 1),
            ),
          ],
          scannedEvents: 50,
          scannedRooms: 1,
          complete: true,
          limited: false,
        ),
      );
      await tester.pump();
      expect(find.text('An apricot'), findsOneWidget);
      expect(find.text('2026-01-01 00:00:00'), findsOneWidget);
      expect(find.textContaining('50 indexed messages'), findsOneWidget);
      await tester.enterText(input, '  apricot ');
      await tester.pump(const Duration(milliseconds: 150));
      expect(backend.calls.length, 1);
      expect(backend.cancelled, 0);
      expect(find.text('An apricot'), findsOneWidget);
      await tester.enterText(input, 'pear');
      await tester.pump();
      expect(backend.cancelled, 1);
      expect(find.text('An apricot'), findsNothing);
      await tester.pump(const Duration(milliseconds: 250));
      expect(backend.calls.last.query, 'pear');
      await tester.tap(find.text('All rooms'));
      await tester.pump(const Duration(milliseconds: 250));
      expect(backend.calls.last.room, isNull);
      expect(backend.cancelled, 2);
    },
  );
  testWidgets(
    'a backend without pagination reports coverage without a dead continuation button',
    (tester) async {
      final backend = await open(tester);
      expect(
        find.textContaining('Search stays on this device'),
        findsOneWidget,
      );
      await tester.enterText(
        find.byKey(const ValueKey('cached-search-query')),
        'pear',
      );
      await tester.pump(const Duration(milliseconds: 250));
      backend.streams.last.add(
        const CachedSearchSnapshot(
          results: [],
          scannedEvents: 100000,
          scannedRooms: 12,
          complete: true,
          limited: true,
        ),
      );
      await tester.pump();
      expect(find.text('Load more matches'), findsNothing);
      expect(find.textContaining('Limit reached'), findsNothing);
      expect(find.text('No matches in the available results'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('synchronous search failure is visible and retryable', (
    tester,
  ) async {
    final backend = await open(
      tester,
      source: SearchFake()
        ..failure = const ChatFailure('Search is unavailable.'),
    );
    await tester.enterText(
      find.byKey(const ValueKey('cached-search-query')),
      'pear',
    );
    await tester.pump(const Duration(milliseconds: 250));
    await tester.pumpAndSettle();
    expect(find.text('Search is unavailable.'), findsOneWidget);
    backend.failure = null;
    await tester.tap(find.text('Retry search'));
    await tester.pump(const Duration(milliseconds: 250));
    backend.streams.single.add(
      const CachedSearchSnapshot(
        results: [],
        scannedEvents: 5,
        scannedRooms: 1,
        complete: true,
        limited: false,
      ),
    );
    await tester.pumpAndSettle();
    expect(backend.calls.length, 2);
    expect(find.text('Search is unavailable.'), findsNothing);
    expect(find.text('No matches in cached messages'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'search ending without a snapshot leaves a retry instead of a spinner',
    (tester) async {
      final backend = await open(tester);
      await tester.enterText(
        find.byKey(const ValueKey('cached-search-query')),
        'pear',
      );
      await tester.pump(const Duration(milliseconds: 250));
      await backend.streams.single.close();
      await tester.pumpAndSettle();
      expect(
        find.text('Search ended before results arrived. Try again.'),
        findsOneWidget,
      );
      expect(find.text('Retry search'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );
}
