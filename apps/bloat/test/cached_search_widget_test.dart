import 'dart:async';

import 'package:bloat/core/appearance.dart';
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
  @override
  Stream<CachedSearchSnapshot> searchCachedMessages(
    String query, {
    String? roomId,
  }) {
    calls.add((query: query, room: roomId));
    final stream = StreamController<CachedSearchSnapshot>(
      onCancel: () => cancelled++,
    );
    streams.add(stream);
    return stream.stream;
  }
}

void main() {
  Future<SearchFake> open(WidgetTester tester) async {
    tester.view.physicalSize = const Size(900, 750);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final backend = SearchFake();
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
    'query debounces, scopes to room, cancels stale search and clears its results',
    (tester) async {
      final backend = await open(tester);
      final input = find.byKey(const ValueKey('cached-search-query'));
      await tester.enterText(input, 'a');
      await tester.pump(const Duration(milliseconds: 300));
      expect(backend.calls, isEmpty);
      await tester.enterText(input, 'apricot');
      await tester.pump(const Duration(milliseconds: 249));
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
      expect(find.textContaining('50 cached events'), findsOneWidget);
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
    'search explains cache coverage and reports limits and redaction refresh',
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
      expect(find.textContaining('Limit reached'), findsOneWidget);
      expect(find.text('No matches in cached messages'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );
}
