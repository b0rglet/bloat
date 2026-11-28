import 'dart:async';
import 'dart:typed_data';

import 'package:bloat/app/glass_widgets.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/history_backend.dart';
import 'package:bloat/core/maintenance_backend.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/features/search/cached_search_dialog.dart';
import 'package:bloat/features/search/history_export_dialog.dart';
import 'package:bloat/platform/desktop_services.dart';
import 'package:desktop_services/desktop_services.dart'
    show DesktopErrorCode, DesktopException;
import 'package:flutter_test/flutter_test.dart';

import 'chat_controller_test.dart' show ControlledBackend, firstRoom;
import 'support/generic_platform.dart';

class _History extends ControlledBackend
    implements HistoryBackend, CachedSearchBackend {
  int loads = 0, loadCancels = 0, exportCancels = 0;
  Completer<void>? historyCancelGate, exportCancelGate;
  CachedSearchSnapshot? searchResult;
  late StreamController<HistoryProgress> progress;
  late final exports = StreamController<HistoryExportBatch>(
    onCancel: () async {
      exportCancels++;
      await exportCancelGate?.future;
    },
  );
  @override
  Stream<HistoryProgress> loadHistory(String roomId, {int pageLimit = 10}) {
    expect(roomId, firstRoom.id);
    expect(pageLimit, 10);
    loads++;
    progress = StreamController<HistoryProgress>(
      onCancel: () async {
        loadCancels++;
        await historyCancelGate?.future;
      },
    );
    return progress.stream;
  }

  @override
  Stream<HistoryExportBatch> exportCachedHistory(String roomId) =>
      exports.stream;
  @override
  Stream<CachedSearchSnapshot> searchCachedMessages(
    String query, {
    String? roomId,
    bool oldestFirst = false,
  }) => Stream.value(
    searchResult ??
        const CachedSearchSnapshot(
          results: [],
          scannedEvents: 0,
          scannedRooms: 1,
          complete: true,
          limited: false,
        ),
  );
}

class _Save implements DesktopFileSave {
  final bytes = BytesBuilder();
  Completer<void>? writeGate, commitGate;
  int commits = 0, cancels = 0;
  bool failWrite = false;
  @override
  Future<void> write(Uint8List value) async {
    await writeGate?.future;
    if (failWrite) throw StateError('disk full');
    bytes.add(value);
  }

  @override
  Future<void> commit() async {
    commits++;
    await commitGate?.future;
  }

  @override
  Future<void> cancel() async {
    cancels++;
  }
}

class _Desktop extends DesktopServices {
  int saves = 0;
  String? savedName;
  final destination = _Save();
  bool cancelPicker = false;
  Object? pickerError;
  @override
  bool get filesAvailable => true;
  @override
  Future<DesktopFileSave?> beginFileSave(String name, {int? viewId}) async {
    saves++;
    if (pickerError case final error?) throw error;
    savedName = name;
    return cancelPicker ? null : destination;
  }
}

Future<void> show(
  WidgetTester tester,
  Widget child, {
  Size size = const Size(1000, 900),
  double scale = 1,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  addTearDown(() => tester.pumpWidget(const SizedBox.shrink()));
  await tester.pumpWidget(
    BloatApplication(
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context)
            .copyWith(textScaler: TextScaler.linear(scale)),
        child: child!,
      ),
      home: child,
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> searchRoom(WidgetTester tester) async {
  await tester.enterText(
    find.byKey(const ValueKey('cached-search-query')),
    'apricot',
  );
  await tester.pump(const Duration(milliseconds: 150));
  await tester.pump();
}

void main() {
  useGenericPlatform();
  for (final scale in [1.0, 1.5, 2.0]) {
    genericTestWidgets(
      'search controls and results fit a narrow window, ${scale}x text',
      (tester) async {
        final backend = _History()
          ..searchResult = CachedSearchSnapshot(
            results: [
              CachedMessageMatch(
                roomId: firstRoom.id,
                roomName: firstRoom.name,
                eventId: r'$match',
                senderId: '@friend:test',
                body: 'A cached message',
                timestamp: DateTime(2026),
              ),
            ],
            scannedEvents: 80,
            scannedRooms: 1,
            complete: true,
            limited: false,
          );
        await show(
          tester,
          CachedSearchDialog(backend: backend, room: firstRoom),
          size: const Size(480, 420),
          scale: scale,
        );
        final input = find.byKey(const ValueKey('cached-search-query'));
        expect(input.hitTestable(), findsOneWidget);
        await tester.enterText(input, 'cached');
        await tester.pump(const Duration(milliseconds: 250));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        await tester.scrollUntilVisible(
          find.text('A cached message'),
          140,
          scrollable: find.descendant(
            of: find.byType(CustomScrollView),
            matching: find.byType(Scrollable),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('A cached message').hitTestable(), findsOneWidget);
        expect(input.hitTestable(), findsOneWidget);
        expect(find.text('Done').hitTestable(), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );

    genericTestWidgets(
      'export controls remain reachable at narrow size, ${scale}x text',
      (tester) async {
        final backend = _History(), desktop = _Desktop();
        await show(
          tester,
          HistoryExportDialog(
            backend: backend,
            room: firstRoom,
            desktop: desktop,
          ),
          size: const Size(480, 420),
          scale: scale,
        );
        expect(tester.takeException(), isNull);
        final save = find.text('Save export…');
        expect(save.hitTestable(), findsOneWidget);
        await tester.tap(save);
        await tester.pump();
        backend.exports.add(
          const HistoryExportBatch(
            messages: [],
            scannedEvents: 250000,
            finished: true,
            limited: false,
          ),
        );
        unawaited(backend.exports.close());
        await tester.pumpAndSettle();
        expect(desktop.destination.commits, 1);
        expect(tester.takeException(), isNull);
      },
    );
  }

  genericTestWidgets(
    'history loading stops immediately while cancellation is acknowledged',
    (tester) async {
      final backend = _History()..historyCancelGate = Completer<void>();
      addTearDown(() => backend.historyCancelGate!.complete());
      await show(tester, CachedSearchDialog(backend: backend, room: firstRoom));
      expect(backend.loads, 0);
      await searchRoom(tester);
      await tester.pump();
      expect(backend.loads, 1);
      backend.progress.add(
        const HistoryProgress(
          pages: 1,
          events: 100,
          reachedStart: false,
          finished: false,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('100 events checked'), findsOneWidget);
      await tester.tap(find.text('Cancel history loading'));
      await tester.pumpAndSettle();
      expect(backend.loadCancels, 1);
      expect(
        find.textContaining('Already loaded messages remain searchable'),
        findsOneWidget,
      );
      expect(find.text('Cancel history loading'), findsNothing);
      expect(backend.historyCancelGate!.isCompleted, isFalse);
      expect(tester.takeException(), isNull);
    },
  );

  genericTestWidgets('switching search scope cancels room history work', (
    tester,
  ) async {
    final backend = _History();
    await show(tester, CachedSearchDialog(backend: backend, room: firstRoom));
    await searchRoom(tester);
    await tester.pump();
    await tester.tap(find.text('All rooms'));
    await tester.pumpAndSettle();
    expect(backend.loadCancels, 1);
    expect(find.text('Load older history'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  for (final ending in ['complete', 'cancel', 'error']) {
    genericTestWidgets(
      'imported history updates the active query after $ending',
      (tester) async {
        final backend = _History()
          ..searchResult = const CachedSearchSnapshot(
            results: [],
            scannedEvents: 0,
            scannedRooms: 1,
            complete: true,
            limited: false,
          );
        await show(
          tester,
          CachedSearchDialog(backend: backend, room: firstRoom),
        );
        await tester.enterText(
          find.byKey(const ValueKey('cached-search-query')),
          'apricot',
        );
        await tester.pump(const Duration(milliseconds: 100));
        await tester.pumpAndSettle();
        expect(
          find.text('No matches yet in the indexed history'),
          findsOneWidget,
        );
        expect(backend.loads, 1);
        backend.searchResult = CachedSearchSnapshot(
          results: [
            CachedMessageMatch(
              roomId: firstRoom.id,
              roomName: firstRoom.name,
              eventId: r'$older',
              senderId: '@peer:test',
              body: 'Old apricot',
              timestamp: DateTime(2025),
            ),
          ],
          scannedEvents: 200,
          scannedRooms: 1,
          complete: true,
          limited: false,
        );
        backend.progress.add(
          HistoryProgress(
            pages: 1,
            events: 100,
            reachedStart: ending == 'complete',
            finished: ending == 'complete',
          ),
        );
        await tester.pump();
        if (ending == 'cancel') {
          await tester.tap(find.text('Cancel history loading'));
        } else if (ending == 'error') {
          backend.progress.addError(
            const ChatFailure('History connection lost.'),
          );
        }
        await tester.pumpAndSettle();
        if (ending == 'error') {
          expect(find.text('History connection lost.'), findsOneWidget);
        }
        expect(find.text('Old apricot'), findsOneWidget);
        expect(backend.loads, 1);
        unawaited(backend.progress.close());
      },
    );
  }

  genericTestWidgets(
    'room search continues beyond a batch without a click or corpus cap',
    (tester) async {
      final backend = _History();
      await show(tester, CachedSearchDialog(backend: backend, room: firstRoom));
      await searchRoom(tester);
      await tester.pump();
      backend.progress.add(
        const HistoryProgress(
          pages: 10,
          events: 1000,
          reachedStart: false,
          finished: true,
        ),
      );
      await backend.progress.close();
      await tester.pumpAndSettle();
      expect(backend.loads, 2);
      for (var batch = 1; batch < 101; batch++) {
        backend.progress.add(
          const HistoryProgress(
            pages: 10,
            events: 1000,
            reachedStart: false,
            finished: true,
          ),
        );
        await backend.progress.close();
        await tester.pumpAndSettle();
      }
      backend.progress.add(
        const HistoryProgress(
          pages: 1,
          events: 2,
          reachedStart: false,
          finished: false,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('101002 events checked'), findsOneWidget);
      expect(backend.loads, 102);
    },
  );

  genericTestWidgets(
    'empty history pages continue and a later match appears automatically',
    (tester) async {
      final backend = _History();
      await show(tester, CachedSearchDialog(backend: backend, room: firstRoom));
      await searchRoom(tester);
      backend.progress.add(
        const HistoryProgress(
          pages: 10,
          events: 0,
          reachedStart: false,
          finished: true,
        ),
      );
      await backend.progress.close();
      await tester.pump(const Duration(seconds: 1));
      expect(backend.loads, 2);
      backend.searchResult = CachedSearchSnapshot(
        results: [
          CachedMessageMatch(
            roomId: firstRoom.id,
            roomName: firstRoom.name,
            eventId: r'$old',
            senderId: '@b:test',
            body: 'First apricot in the room',
            timestamp: DateTime(2022),
          ),
        ],
        scannedEvents: 4,
        scannedRooms: 1,
        complete: true,
        limited: false,
      );
      backend.progress.add(
        const HistoryProgress(
          pages: 1,
          events: 4,
          reachedStart: true,
          finished: true,
        ),
      );
      await backend.progress.close();
      await tester.pumpAndSettle();
      expect(find.text('First apricot in the room'), findsOneWidget);
    },
  );

  genericTestWidgets('reaching the beginning stops room history loading', (
    tester,
  ) async {
    final backend = _History();
    await show(tester, CachedSearchDialog(backend: backend, room: firstRoom));
    await searchRoom(tester);
    await tester.pump();
    backend.progress.add(
      const HistoryProgress(
        pages: 2,
        events: 25,
        reachedStart: true,
        finished: true,
      ),
    );
    await backend.progress.close();
    await tester.pumpAndSettle();
    expect(
      find.textContaining('Beginning of available history reached'),
      findsOneWidget,
    );
    expect(find.text('Resume history search'), findsNothing);
    expect(find.text('Cancel history loading'), findsNothing);
    expect(backend.loads, 1);
  });

  for (final format in ['Plain text', 'JSON']) {
    genericTestWidgets(
      'export suggests a safe room-specific name for $format',
      (tester) async {
        final backend = _History(), desktop = _Desktop();
        await show(
          tester,
          HistoryExportDialog(
            backend: backend,
            room: const ChatRoom(
              id: '!export:test',
              name: 'Design / Notes: draft?',
            ),
            desktop: desktop,
          ),
        );
        if (format == 'JSON') {
          await tester.tap(find.text('JSON'));
          await tester.pump();
        }
        await tester.tap(find.text('Save export…'));
        await tester.pump();
        expect(
          desktop.savedName,
          'Bloat-Design - Notes- draft-.${format == 'JSON' ? 'json' : 'txt'}',
        );
        backend.exports.add(
          const HistoryExportBatch(
            messages: [],
            scannedEvents: 0,
            finished: true,
            limited: false,
          ),
        );
        unawaited(backend.exports.close());
        await tester.pumpAndSettle();
        expect(desktop.destination.commits, 1);
      },
    );
  }

  genericTestWidgets(
    'export writes incrementally and commits only after stream completion',
    (tester) async {
      final backend = _History(), desktop = _Desktop();
      await show(
        tester,
        HistoryExportDialog(
          backend: backend,
          room: firstRoom,
          desktop: desktop,
        ),
      );
      expect(
        find.textContaining('saved file is not encrypted'),
        findsOneWidget,
      );
      await tester.tap(find.text('Save export…'));
      await tester.pump();
      backend.exports.add(
        HistoryExportBatch(
          messages: [
            HistoryMessage(
              eventId: 'a',
              senderId: '@a:test',
              body: 'Export body ' * 10000,
              timestamp: null,
            ),
          ],
          scannedEvents: 100001,
          finished: false,
          limited: false,
        ),
      );
      await tester.pump();
      expect(desktop.destination.bytes.length, greaterThan(0));
      expect(desktop.destination.commits, 0);
      backend.exports.add(
        const HistoryExportBatch(
          messages: [],
          scannedEvents: 100001,
          finished: true,
          limited: false,
        ),
      );
      await tester.pump();
      expect(desktop.destination.commits, 0);
      unawaited(backend.exports.close());
      await tester.pumpAndSettle();
      expect(desktop.destination.commits, 1);
      expect(
        find.text('Conversation export saved. 1 text messages.'),
        findsOneWidget,
      );
    },
  );

  genericTestWidgets('legacy limited export cannot replace the destination', (
    tester,
  ) async {
    final backend = _History(), desktop = _Desktop();
    await show(
      tester,
      HistoryExportDialog(backend: backend, room: firstRoom, desktop: desktop),
    );
    await tester.tap(find.text('Save export…'));
    await tester.pump();
    backend.exports.add(
      const HistoryExportBatch(
        messages: [],
        scannedEvents: 100000,
        finished: true,
        limited: true,
      ),
    );
    unawaited(backend.exports.close());
    await tester.pumpAndSettle();
    expect(desktop.destination.commits, 0);
    expect(desktop.destination.cancels, greaterThan(0));
    expect(find.textContaining('The export was incomplete.'), findsOneWidget);
  });

  genericTestWidgets(
    'atomic publication disables Cancel and reports finishing',
    (tester) async {
      final backend = _History(), desktop = _Desktop();
      final gate = desktop.destination.commitGate = Completer<void>();
      addTearDown(() {
        if (!gate.isCompleted) gate.complete();
      });
      await show(
        tester,
        HistoryExportDialog(
          backend: backend,
          room: firstRoom,
          desktop: desktop,
        ),
      );
      await tester.tap(find.text('Save export…'));
      await tester.pump();
      backend.exports.add(
        const HistoryExportBatch(
          messages: [],
          scannedEvents: 0,
          finished: true,
          limited: false,
        ),
      );
      unawaited(backend.exports.close());
      // The busy indicator intentionally keeps animating until commit completes.
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(desktop.destination.commits, 1);
      expect(find.text('Finishing export…'), findsOneWidget);
      expect(
        tester
            .widget<BloatTextButton>(
              find.widgetWithText(BloatTextButton, 'Cancel export'),
            )
            .onPressed,
        isNull,
      );
      expect(
        tester
            .widget<BloatTextButton>(
              find.widgetWithText(BloatTextButton, 'Done'),
            )
            .onPressed,
        isNotNull,
      );
      expect(desktop.destination.cancels, 0);
      gate.complete();
      await tester.pumpAndSettle();
      expect(find.text('Finishing export…'), findsNothing);
      expect(
        find.text('Conversation export saved. 0 text messages.'),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    },
  );

  genericTestWidgets(
    'unexpected export termination leaves destination untouched',
    (tester) async {
      final backend = _History(), desktop = _Desktop();
      await show(
        tester,
        HistoryExportDialog(
          backend: backend,
          room: firstRoom,
          desktop: desktop,
        ),
      );
      await tester.tap(find.text('Save export…'));
      await tester.pump();
      backend.exports.add(
        const HistoryExportBatch(
          messages: [],
          scannedEvents: 50,
          finished: false,
          limited: false,
        ),
      );
      unawaited(backend.exports.close());
      await tester.pumpAndSettle();
      expect(
        find.text('The export ended before it was complete. Try again.'),
        findsOneWidget,
      );
      expect(desktop.destination.commits, 0);
      expect(desktop.destination.cancels, greaterThan(0));
    },
  );

  genericTestWidgets('export shows the actionable native save failure', (
    tester,
  ) async {
    final desktop = _Desktop()
      ..pickerError = const DesktopException(
        DesktopErrorCode.denied,
        'Choose a writable destination.',
      );
    await show(
      tester,
      HistoryExportDialog(
        backend: _History(),
        room: firstRoom,
        desktop: desktop,
      ),
    );
    await tester.tap(find.text('Save export…'));
    await tester.pumpAndSettle();
    expect(
      find.textContaining('Choose a writable destination.'),
      findsOneWidget,
    );
    expect(desktop.destination.commits, 0);
  });
  genericTestWidgets('terminal error after last batch cannot publish output', (
    tester,
  ) async {
    final backend = _History(), desktop = _Desktop();
    await show(
      tester,
      HistoryExportDialog(backend: backend, room: firstRoom, desktop: desktop),
    );
    await tester.tap(find.text('Save export…'));
    await tester.pump();
    backend.exports.add(
      const HistoryExportBatch(
        messages: [],
        scannedEvents: 0,
        finished: true,
        limited: false,
      ),
    );
    await tester.pump();
    backend.exports.addError(StateError('transport closed'));
    unawaited(backend.exports.close());
    await tester.pumpAndSettle();
    expect(desktop.destination.commits, 0);
    expect(desktop.destination.cancels, greaterThan(0));
    expect(find.textContaining('Could not save the export.'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  genericTestWidgets(
    'cancellation detaches immediately while native acknowledgement is pending',
    (tester) async {
      final backend = _History()..exportCancelGate = Completer<void>();
      final desktop = _Desktop();
      addTearDown(() => backend.exportCancelGate!.complete());
      await show(
        tester,
        HistoryExportDialog(
          backend: backend,
          room: firstRoom,
          desktop: desktop,
        ),
      );
      await tester.tap(find.text('Save export…'));
      await tester.pump();
      await tester.tap(find.text('Cancel export'));
      await tester.pumpAndSettle();
      expect(backend.exportCancels, 1);
      expect(backend.exportCancelGate!.isCompleted, isFalse);
      expect(desktop.destination.commits, 0);
      expect(desktop.destination.cancels, greaterThan(0));
      expect(find.text('Save export…'), findsOneWidget);
      expect(find.text('Cancel export'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  genericTestWidgets(
    'cancelling destination picker does not start a history stream',
    (tester) async {
      final backend = _History(), desktop = _Desktop()..cancelPicker = true;
      await show(
        tester,
        HistoryExportDialog(
          backend: backend,
          room: firstRoom,
          desktop: desktop,
        ),
      );
      await tester.tap(find.text('Save export…'));
      await tester.pumpAndSettle();
      expect(backend.exports.hasListener, isFalse);
      expect(desktop.destination.commits, 0);
    },
  );

  genericTestWidgets(
    'a blocked destination write applies stream backpressure',
    (tester) async {
      final backend = _History(), desktop = _Desktop();
      await show(
        tester,
        HistoryExportDialog(
          backend: backend,
          room: firstRoom,
          desktop: desktop,
        ),
      );
      await tester.tap(find.text('Save export…'));
      await tester.pump();
      desktop.destination.writeGate = Completer<void>();
      backend.exports.add(
        HistoryExportBatch(
          messages: [
            HistoryMessage(
              eventId: 'a',
              senderId: '@a:test',
              body: 'Export body ' * 10000,
              timestamp: null,
            ),
          ],
          scannedEvents: 1,
          finished: false,
          limited: false,
        ),
      );
      await tester.pump();
      expect(backend.exports.isPaused, isTrue);
      await tester.tap(find.text('Cancel export'));
      await tester.pump();
      desktop.destination.writeGate!.complete();
      await tester.pumpAndSettle();
      expect(desktop.destination.commits, 0);
      expect(tester.takeException(), isNull);
    },
  );
}
