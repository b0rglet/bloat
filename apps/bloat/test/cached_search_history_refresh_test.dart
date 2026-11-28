import 'dart:async';
import 'dart:math' as math;

import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/history_backend.dart';
import 'package:bloat/core/maintenance_backend.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/features/search/cached_search_dialog.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glass/glass.dart';

import 'chat_controller_test.dart' show ControlledBackend, firstRoom;

CachedMessageMatch _match(int i) => CachedMessageMatch(
  roomId: firstRoom.id,
  roomName: firstRoom.name,
  eventId: '\$m$i',
  senderId: '@peer:test',
  body: 'apricot message $i',
  timestamp: DateTime(2026).subtract(Duration(hours: i)),
);

/// Follows the native search stream (search.rs): a search first catches up
/// pending index work with empty, incomplete batches, then publishes complete
/// pages and stays open, polling the index revision every 250 ms. A changed
/// revision ends it with an invalidated batch.
class _IndexingRoom extends ControlledBackend
    implements HistoryBackend, PagedCachedSearchBackend {
  var indexed = 2000, pending = 0, matches = 60, searches = 0, loads = 0;
  StreamController<CachedSearchSnapshot>? open;
  late StreamController<HistoryProgress> progress;
  Completer<void>? hold;
  Object? failNext;

  @override
  Stream<HistoryProgress> loadHistory(String roomId, {int pageLimit = 10}) {
    loads++;
    return (progress = StreamController<HistoryProgress>()).stream;
  }

  @override
  Stream<HistoryExportBatch> exportCachedHistory(String roomId) =>
      const Stream.empty();

  @override
  Future<void> nextCachedSearchPage(int searchId) async {}

  @override
  Stream<CachedSearchSnapshot> searchCachedMessages(
    String query, {
    String? roomId,
    bool oldestFirst = false,
  }) {
    final id = ++searches;
    final sink = open = StreamController<CachedSearchSnapshot>();
    unawaited(() async {
      while (pending > 0) {
        sink.add(
          CachedSearchSnapshot(
            results: const [],
            scannedEvents: indexed,
            scannedRooms: 1,
            complete: false,
            limited: false,
            searchId: id,
            pendingEvents: pending,
          ),
        );
        await Future<void>.delayed(const Duration(milliseconds: 40));
        final step = math.min(pending, 50);
        pending -= step;
        indexed += step;
      }
      // Catching up, taking the snapshot and reading a page take time.
      await Future<void>.delayed(const Duration(milliseconds: 40));
      await hold?.future;
      if (sink.isClosed) return;
      if (failNext case final error?) {
        failNext = null;
        sink.addError(error);
        return;
      }
      sink.add(
        CachedSearchSnapshot(
          results: [for (var i = 0; i < matches; i++) _match(i)],
          scannedEvents: indexed,
          scannedRooms: 1,
          complete: true,
          limited: false,
          searchId: id,
        ),
      );
    }());
    return sink.stream;
  }

  /// A backfilled page was stored. [edited] pages bump the index revision.
  Future<void> storePage({required bool edited}) async {
    pending += 100;
    matches += 5;
    if (!edited) return;
    final stale = open;
    await Future<void>.delayed(const Duration(milliseconds: 250));
    if (stale == null || stale.isClosed) return;
    stale.add(
      CachedSearchSnapshot(
        results: const [],
        scannedEvents: indexed,
        scannedRooms: 1,
        complete: true,
        limited: false,
        invalidated: true,
      ),
    );
    await stale.close();
  }
}

void main() {
  late _IndexingRoom backend;
  late ScrollPosition position;
  Object? chosen;
  final rows = find.byWidgetPredicate(
    (w) => w is GlassButton && '${w.key}'.contains(r'$m'),
  );
  Finder row(int i) => find.byWidgetPredicate(
    (w) =>
        w is GlassButton &&
        w.key is ValueKey<String> &&
        (w.key! as ValueKey<String>).value.endsWith('/\$m$i'),
  );
  final spinner = find.byType(CupertinoActivityIndicator);

  Future<void> openSearch(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1000, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    backend = _IndexingRoom();
    chosen = null;
    await tester.pumpWidget(
      BloatApplication(
        home: Builder(
          builder: (context) => CupertinoButton(
            onPressed: () async {
              chosen = await showBloatDialog<Object?>(
                context: context,
                builder: (_) =>
                    CachedSearchDialog(backend: backend, room: firstRoom),
              );
            },
            child: const Text('Search'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Search'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('cached-search-query')),
      'apricot',
    );
    await tester.pump(const Duration(milliseconds: 150));
    await tester.pumpAndSettle();
    expect(backend.loads, 1, reason: 'a room search loads older history');
    position = tester
        .state<ScrollableState>(
          find.ancestor(of: rows.first, matching: find.byType(Scrollable)),
        )
        .position;
    position.jumpTo(400);
    await tester.pump();
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 1));
    });
  }

  /// Checks every frame for [ms]: the rows stay, in the same place, with no
  /// spinner inserted above them and the reader's scroll position kept.
  Future<void> expectSteady(WidgetTester tester, int ms) async {
    final y = tester.getTopLeft(row(6)).dy;
    for (var elapsed = 0; elapsed < ms; elapsed += 16) {
      await tester.pump(const Duration(milliseconds: 16));
      expect(rows, findsWidgets, reason: 'rows at ${elapsed}ms');
      expect(tester.getTopLeft(row(6)).dy, y, reason: 'row 6 at ${elapsed}ms');
      expect(position.pixels, 400, reason: 'scroll at ${elapsed}ms');
      expect(spinner, findsNothing, reason: 'spinner at ${elapsed}ms');
    }
  }

  void historyPage(int pages, {bool finished = false}) => backend.progress.add(
    HistoryProgress(
      pages: pages,
      events: pages * 100,
      reachedStart: false,
      finished: finished,
    ),
  );

  testWidgets(
    'an index change while history loads refreshes results in place',
    (tester) async {
      await openSearch(tester);
      historyPage(1);
      unawaited(backend.storePage(edited: true));
      await expectSteady(tester, 900);
      expect(backend.searches, 2);
      position.jumpTo(0);
      await tester.pump();
      expect(
        tester
            .widget<Text>(find.byKey(const ValueKey('cached-search-coverage')))
            .data,
        startsWith('65 matches loaded'),
      );
    },
  );

  testWidgets('each finished history load refreshes without moving results', (
    tester,
  ) async {
    await openSearch(tester);
    historyPage(1);
    unawaited(backend.storePage(edited: false));
    await expectSteady(tester, 300);
    historyPage(2, finished: true);
    await backend.progress.close();
    await expectSteady(tester, 600);
    expect(backend.searches, 2);
    expect(backend.loads, 2, reason: 'the next history load starts');
  });

  testWidgets('rows replaced by a refresh cannot be opened until it ends', (
    tester,
  ) async {
    await openSearch(tester);
    backend.hold = Completer<void>();
    historyPage(1);
    unawaited(backend.storePage(edited: true));
    await tester.pump(const Duration(milliseconds: 600));
    expect(backend.searches, 2);
    await tester.tap(row(6));
    await tester.pump();
    expect(chosen, isNull);
    expect(row(6), findsOneWidget);

    backend.hold!.complete();
    await tester.pump(const Duration(milliseconds: 100));
    await tester.tap(row(6));
    await tester.pumpAndSettle();
    expect(chosen, isA<CachedMessageMatch>());
    expect((chosen! as CachedMessageMatch).eventId, r'$m6');
  });

  testWidgets('a failed refresh removes the rows it was replacing', (
    tester,
  ) async {
    await openSearch(tester);
    backend.failNext = const ChatFailure('The search index is busy.');
    historyPage(1);
    unawaited(backend.storePage(edited: true));
    await tester.pump(const Duration(milliseconds: 600));
    expect(rows, findsNothing);
    expect(find.text('The search index is busy.'), findsOneWidget);
    expect(find.text('Retry search'), findsOneWidget);
  });
}
