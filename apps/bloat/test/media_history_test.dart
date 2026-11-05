import 'dart:async';

import 'package:bloat/core/media_backend.dart';
import 'package:bloat/core/media_history.dart';
import 'package:bloat/core/models.dart';
import 'package:flutter_test/flutter_test.dart';

class PagedMediaFake implements MediaHistoryBackend {
  final calls = <String?>[];
  bool fail = false, empty = false, hasOlder = true;
  int missingKeys = 0, skippedItems = 0;
  Completer<MediaHistoryPage>? pending;
  @override
  Future<MediaHistoryPage> roomMedia(String roomId, {String? from}) async {
    calls.add(from);
    if (pending != null) return pending!.future;
    if (fail) throw const ChatFailure('Offline. Try again.');
    final index = from == null ? 0 : int.parse(from);
    return MediaHistoryPage(
      items: [
        if (!empty)
          ChatMessage(
            id: 'media-$index',
            eventId: '\$media-$index',
            senderId: '@peer:test',
            senderName: 'Peer',
            body: 'file-$index.bin',
            timestamp: DateTime(2026),
            attachment: Attachment(
              name: 'file-$index.bin',
              mime: 'application/octet-stream',
              size: 512,
              image: false,
              encrypted: true,
            ),
          ),
      ],
      scanned: 100,
      missingKeys: missingKeys,
      skippedItems: skippedItems,
      nextBatch: hasOlder ? '${index + 1}' : null,
    );
  }
}

void main() {
  testWidgets(
    'late SDK keys refresh only visible media and stop after bounded retries',
    (tester) async {
      final backend = PagedMediaFake()..missingKeys = 1;
      final model = MediaHistoryController(backend, '!room:test')
        ..setVisible(true);
      await model.refresh();
      await tester.pump(const Duration(milliseconds: 500));
      expect(backend.calls.length, 2);
      await tester.pump(const Duration(seconds: 1));
      expect(backend.calls.length, 3);
      await tester.pump(const Duration(seconds: 2));
      expect(backend.calls.length, 4);
      await tester.pump(const Duration(seconds: 20));
      expect(backend.calls.length, 4);
      await model.refresh();
      model.setVisible(false);
      await tester.pump(const Duration(seconds: 20));
      expect(backend.calls.length, 5);
      backend.missingKeys = 0;
      model.setVisible(true);
      await tester.pump(const Duration(milliseconds: 500));
      expect(model.page!.missingKeys, 0);
      expect(backend.calls.length, 6);
      model.dispose();
    },
  );
  test('media pages replace metadata, retain a bounded cursor trail and return to newest', () async {
    final backend = PagedMediaFake();
    final model = MediaHistoryController(backend, '!room:test');
    await model.refresh();
    for (var i = 0; i < 80; i++) {
      await model.older();
    }
    expect(model.pageNumber, 81);
    expect(model.page!.items.length, 1);
    expect(model.page!.items.single.id, 'media-80');
    for (var i = 0; i < 64; i++) {
      await model.newer();
    }
    expect(model.canLoadNewer, isFalse);
    expect(model.pageNumber, 17);
    await model.newest();
    expect(model.pageNumber, 1);
    expect(model.page!.items.single.id, 'media-0');
    expect(model.canLoadNewer, isFalse);
    model.dispose();
  });

  test(
    'failed history keeps visible files and retries the requested page once',
    () async {
      final backend = PagedMediaFake();
      final model = MediaHistoryController(backend, '!room:test');
      await model.refresh();
      backend.fail = true;
      await model.older();
      expect(model.pageNumber, 1);
      expect(model.page!.items.single.id, 'media-0');
      expect(model.error, contains('Offline'));
      backend.fail = false;
      await model.retry();
      expect(model.pageNumber, 2);
      expect(model.page!.items.single.id, 'media-1');
      expect(backend.calls, [null, '1', '1']);
      model.dispose();
    },
  );

  test(
    'hidden/disposed galleries ignore pending results and duplicate requests',
    () async {
      final backend = PagedMediaFake()..pending = Completer();
      final model = MediaHistoryController(backend, '!room:test');
      var notifications = 0;
      model.addListener(() => notifications++);
      final pending = model.refresh();
      await model.refresh();
      expect(backend.calls.length, 1);
      model.dispose();
      backend.pending!.complete(const MediaHistoryPage(items: [], scanned: 10));
      await pending;
      expect(notifications, 1);
      expect(model.page, isNull);
    },
  );

  test(
    'invalid skipped counts preserve the page and its retry cursor',
    () async {
      for (final skipped in [-1, 101]) {
        final backend = PagedMediaFake();
        final model = MediaHistoryController(backend, '!room:test');
        await model.refresh();
        final visible = model.page;
        backend.skippedItems = skipped;
        await model.older();
        expect(model.page, same(visible));
        expect(model.pageNumber, 1);
        expect(model.error, contains('invalid media page'));

        backend
          ..skippedItems = 100
          ..empty = true;
        await model.retry();
        expect(model.pageNumber, 2);
        expect(model.page!.items, isEmpty);
        expect(model.page!.skippedItems, 100);
        expect(model.canLoadOlder, isTrue);
        expect(model.error, isNull);
        expect(backend.calls, [null, '1', '1']);
        model.dispose();
      }
    },
  );
}
