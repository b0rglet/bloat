import 'dart:async';

import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/media_backend.dart';
import 'package:bloat/core/media_history.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/features/media/media_history_view.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'chat_controller_test.dart' show firstRoom;
import 'media_history_widget_test.dart' show GalleryFake;
import 'support/glass_finders.dart';
import 'thread_panes_test.dart' show settleController;

class _Backend extends GalleryFake {
  int rows = 1;
  @override
  Future<MediaHistoryPage> roomMedia(String room, {String? from}) async {
    final page = await super.roomMedia(room, from: from);
    final source = page.items.single;
    return MediaHistoryPage(
      items: List.generate(
        rows,
        (i) => ChatMessage(
          id: '${source.id}-$i',
          eventId: '${source.eventId}-$i',
          senderId: source.senderId,
          senderName: source.senderName,
          body: source.body,
          timestamp: source.timestamp,
          attachment: source.attachment,
        ),
      ),
      scanned: page.scanned,
      nextBatch: page.nextBatch,
    );
  }
}

class _Controller extends ChatController {
  _Controller(super.backend);
  String? revealed;
  @override
  Future<void> showMessageInConversation(ChatRoom room, String eventId) async {
    revealed = eventId;
  }
}

void main() {
  late _Backend backend;
  late _Controller main;
  late MediaHistoryController history;
  Future<void> show(WidgetTester tester, {int rows = 1}) async {
    tester.view.physicalSize = const Size(380, 600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    backend = _Backend()..rows = rows;
    main = _Controller(backend);
    history = MediaHistoryController(backend, firstRoom.id);
    await tester.pumpWidget(
      BloatApplication(
        home: MediaHistoryView(
          controller: main,
          room: firstRoom,
          history: history,
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> close(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    history.dispose();
    await settleController(tester, main.dispose());
  }

  Offset point(WidgetTester tester) =>
      tester.getCenter(find.byType(CustomScrollView));
  ScrollPosition position(WidgetTester tester) =>
      tester.state<ScrollableState>(find.byType(Scrollable)).position;
  Future<void> wheel(WidgetTester tester, Offset delta) async {
    await tester.sendEventToBinding(
      PointerScrollEvent(position: point(tester), scrollDelta: delta),
    );
    await tester.pump();
    await tester.pump();
  }

  final macOS = TargetPlatformVariant.only(TargetPlatform.macOS);

  testWidgets(
    'trackpad swipes turn one page until fingers lift, including at an edge',
    (tester) async {
      await show(tester);
      final trackpad = await tester.createGesture(
        kind: PointerDeviceKind.trackpad,
      );
      final start = point(tester);
      // Right at the newest page is a no-op, even if the same gesture reverses.
      await trackpad.panZoomStart(start);
      await trackpad.panZoomUpdate(start, pan: const Offset(120, 0));
      await trackpad.panZoomUpdate(start, pan: const Offset(-200, 0));
      await trackpad.panZoomEnd();
      await tester.pumpAndSettle();
      expect(history.pageNumber, 1);
      expect(backend.history.calls, [null]);

      await trackpad.panZoomStart(start);
      await trackpad.panZoomUpdate(start, pan: const Offset(-120, 0));
      await tester.pumpAndSettle();
      expect(history.pageNumber, 2);
      expect(find.text('file-1.bin'), findsOneWidget);
      // The metadata request is already finished, but this is still one swipe.
      await trackpad.panZoomUpdate(start, pan: const Offset(-400, 0));
      await trackpad.panZoomUpdate(start, pan: const Offset(200, 0));
      await trackpad.panZoomEnd();
      await tester.pumpAndSettle();
      expect(history.pageNumber, 2);
      expect(backend.history.calls, [null, '1']);

      await tester.tap(findGlassTooltip('Show message'));
      expect(main.revealed, r'$media-1-0');
      await trackpad.panZoomStart(start);
      await trackpad.panZoomUpdate(start, pan: const Offset(120, 0));
      await trackpad.panZoomEnd();
      await tester.pumpAndSettle();
      expect(history.pageNumber, 1);
      expect(tester.takeException(), isNull);
      await close(tester);
    },
    variant: macOS,
  );

  testWidgets('touch swipes page while short gestures and mouse drags do not', (
    tester,
  ) async {
    await show(tester);
    await tester.drag(find.byType(CustomScrollView), const Offset(-30, 0));
    await tester.pumpAndSettle();
    expect(history.pageNumber, 1);
    await tester.drag(
      find.byType(CustomScrollView),
      const Offset(-120, 0),
      kind: PointerDeviceKind.mouse,
    );
    await tester.pumpAndSettle();
    expect(history.pageNumber, 1);
    await tester.drag(find.byType(CustomScrollView), const Offset(-120, 0));
    await tester.pumpAndSettle();
    expect(history.pageNumber, 2);
    await tester.drag(find.byType(CustomScrollView), const Offset(120, 0));
    await tester.pumpAndSettle();
    expect(history.pageNumber, 1);
    expect(tester.takeException(), isNull);
    await close(tester);
  }, variant: macOS);

  testWidgets('horizontal wheel and shift-wheel turn one page per burst', (
    tester,
  ) async {
    await show(tester, rows: 30);
    await wheel(tester, const Offset(25, 1));
    expect(history.pageNumber, 1);
    expect(position(tester).pixels, 0);
    await wheel(tester, const Offset(50, 1));
    expect(history.pageNumber, 2);
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 80));
      await wheel(tester, Offset(i < 3 ? 100 : -100, 0));
    }
    expect(history.pageNumber, 2);
    expect(backend.history.calls, [null, '1']);
    expect(position(tester).pixels, 0);
    await tester.pump(const Duration(milliseconds: 250));
    await wheel(tester, const Offset(-90, 0));
    expect(history.pageNumber, 1);

    await tester.pump(const Duration(milliseconds: 250));
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await wheel(tester, const Offset(0, 90));
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    expect(history.pageNumber, 2);
    expect(position(tester).pixels, 0);
    expect(tester.takeException(), isNull);
    await close(tester);
  }, variant: macOS);

  testWidgets(
    'vertical wheel deltas are unchanged and edge drift cannot turn a page',
    (tester) async {
      await show(tester, rows: 30);
      await wheel(tester, const Offset(0, 40.5));
      expect(position(tester).pixels, closeTo(40.5, .01));
      await wheel(tester, const Offset(0, .75));
      expect(position(tester).pixels, closeTo(41.25, .01));
      position(tester).jumpTo(position(tester).maxScrollExtent);
      await wheel(tester, const Offset(10, 80));
      await wheel(tester, const Offset(120, 0));
      expect(history.pageNumber, 1);
      expect(backend.history.calls, [null]);
      expect(tester.takeException(), isNull);
      await close(tester);
    },
    variant: macOS,
  );

  testWidgets(
    'vertical trackpad motion keeps scrolling and momentum without paging',
    (tester) async {
      await show(tester, rows: 30);
      final trackpad = await tester.createGesture(
        kind: PointerDeviceKind.trackpad,
      );
      final start = point(tester);
      await trackpad.panZoomStart(start);
      for (var i = 1; i <= 5; i++) {
        await trackpad.panZoomUpdate(
          start,
          pan: Offset(i * 10.0, i * -40.0),
          timeStamp: Duration(milliseconds: i * 16),
        );
        await tester.pump(const Duration(milliseconds: 16));
      }
      final during = position(tester).pixels;
      expect(during, greaterThan(0));
      await trackpad.panZoomEnd(timeStamp: const Duration(milliseconds: 96));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 32));
      expect(position(tester).pixels, greaterThan(during));
      await tester.pumpAndSettle();
      expect(history.pageNumber, 1);
      expect(tester.takeException(), isNull);
      await close(tester);
    },
    variant: macOS,
  );

  testWidgets('a swipe begun while loading cannot queue another page', (
    tester,
  ) async {
    await show(tester);
    final pending = Completer<MediaHistoryPage>();
    backend.history.pending = pending;
    final load = history.older();
    await tester.pump();
    final trackpad = await tester.createGesture(
      kind: PointerDeviceKind.trackpad,
    );
    final start = point(tester);
    await trackpad.panZoomStart(start);
    await trackpad.panZoomUpdate(start, pan: const Offset(-20, 0));
    pending.complete(
      MediaHistoryPage(
        items: history.page!.items,
        scanned: 100,
        nextBatch: '2',
      ),
    );
    await load;
    backend.history.pending = null;
    await tester.pump();
    await trackpad.panZoomUpdate(start, pan: const Offset(-180, 0));
    await trackpad.panZoomEnd();
    await tester.pumpAndSettle();
    expect(history.pageNumber, 2);
    expect(backend.history.calls, [null, '1']);
    expect(tester.takeException(), isNull);
    await close(tester);
  }, variant: macOS);
}
