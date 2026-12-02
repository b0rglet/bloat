import 'package:flutter/gestures.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:bloat/app/bloat_app.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/preview_backend.dart';
import 'package:bloat/features/timeline/irc_message_row.dart';
import 'package:bloat/features/timeline/timeline_layout.dart';

void main() {
  void macTest(String name, Future<void> Function(WidgetTester) callback) {
    testWidgets(
      name,
      callback,
      variant: TargetPlatformVariant.only(TargetPlatform.macOS),
    );
  }

  Future<PreviewBackend> showConversation(
    WidgetTester tester, {
    int historySize = 120,
  }) async {
    tester.view.physicalSize = const Size(1180, 780);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final backend = PreviewBackend(historySize: historySize);
    await tester.pumpWidget(BloatApp(initialBackend: backend));
    await tester.pumpAndSettle();
    await tester.tap(find.text('General'));
    await tester.pumpAndSettle();
    if (historySize > 30) {
      await backend.loadEarlier(1);
      await tester.pumpAndSettle();
    }
    return backend;
  }

  Finder getTimeline() => find.byKey(const ValueKey('timeline-viewport'));
  Finder getHandle() => find.byKey(const ValueKey('username-column-resize'));
  ScrollableState getScroll(WidgetTester tester) =>
      tester.state<ScrollableState>(
        find
            .descendant(of: getTimeline(), matching: find.byType(Scrollable))
            .first,
      );

  macTest(
    'dragging the name divider moves every message column and survives room switching',
    (tester) async {
      await showConversation(tester);
      final row = tester.widget<MessageRow>(find.byType(MessageRow).first);
      final name = find.byKey(ValueKey('username-column-${row.message.id}'));
      final body = find.byKey(ValueKey('message-body-${row.message.id}'));
      final initialBodyX = tester.getTopLeft(body).dx;
      expect(tester.getSize(name).width, TimelineLayout.defaultUsernameWidth);
      expect(
        initialBodyX,
        closeTo(
          tester.getTopRight(name).dx + TimelineLayout.separatorWidth,
          .01,
        ),
      );

      await tester.drag(
        getHandle(),
        const Offset(80, 0),
        kind: PointerDeviceKind.mouse,
      );
      await tester.pumpAndSettle();
      expect(
        tester.getSize(name).width,
        closeTo(TimelineLayout.defaultUsernameWidth + 80, 1),
      );
      expect(tester.getTopLeft(body).dx - initialBodyX, closeTo(80, 1));
      final widths = tester
          .widgetList<MessageRow>(find.byType(MessageRow))
          .map((row) => row.usernameColumnWidth)
          .toSet();
      expect(widths.length, 1);

      await tester.tap(find.text('Design studio'));
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<MessageRow>(find.byType(MessageRow).first)
            .usernameColumnWidth,
        widths.single,
      );
      // Room switching removes focus from the old handle; reset by double-clicking.
      await tester.tap(getHandle());
      await tester.pump(const Duration(milliseconds: 80));
      await tester.tap(getHandle());
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<MessageRow>(find.byType(MessageRow).first)
            .usernameColumnWidth,
        TimelineLayout.defaultUsernameWidth,
      );
    },
  );

  macTest('names clip within their column and multiline bodies stay aligned', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(700, 500);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final message = ChatMessage(
      id: 'long',
      senderId: '@long:test',
      senderName: 'A very long display name that will not fit',
      body: 'First line\nSecond line',
      timestamp: DateTime(2026, 10, 28, 9, 12),
    );
    await tester.pumpWidget(
      BloatApplication(
        home: CupertinoPageScaffold(
          child: Align(
            alignment: Alignment.topLeft,
            child: SizedBox(
              width: 500,
              child: MessageRow(message: message, usernameColumnWidth: 100),
            ),
          ),
        ),
      ),
    );
    final name = tester.widget<Text>(find.text(message.senderName));
    expect(name.maxLines, 1);
    expect(name.overflow, TextOverflow.ellipsis);
    expect(name.textAlign, TextAlign.right);
    final nameBox = find.byKey(const ValueKey('username-column-long'));
    final body = find.byKey(const ValueKey('message-body-long'));
    expect(
      tester.getTopLeft(body).dx,
      tester.getTopRight(nameBox).dx + TimelineLayout.separatorWidth,
    );
    expect(tester.getSize(body).height, greaterThan(30));
    expect(tester.takeException(), isNull);
  });

  macTest('actions read as IRC shows them, quoted or not', (tester) async {
    const action = 'slaps River around a bit with a large trout';
    final message = ChatMessage(
      id: 'action',
      senderId: '@morgan:test',
      senderName: 'Morgan',
      body: action,
      emote: true,
      timestamp: DateTime(2026, 10, 28, 9, 12),
      reply: const ReplyPreview(
        eventId: r'$wave',
        senderId: '@river:test',
        senderName: 'River',
        body: 'waves',
        unavailable: false,
        emote: true,
      ),
    );
    await tester.pumpWidget(
      BloatApplication(
        home: CupertinoPageScaffold(
          child: Align(
            alignment: Alignment.topLeft,
            child: SizedBox(
              width: 600,
              child: MessageRow(message: message, usernameColumnWidth: 100),
            ),
          ),
        ),
      ),
    );
    // The name column marks the action; the message names who did it.
    final column = find.byKey(const ValueKey('username-column-action'));
    expect(
      find.descendant(of: column, matching: find.text('*')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: column, matching: find.text('Morgan')),
      findsNothing,
    );
    final body = tester.renderObject<RenderParagraph>(
      find.descendant(
        of: find.byKey(const ValueKey('message-body-action')),
        matching: find.byType(RichText),
      ),
    );
    expect(body.text.toPlainText(), 'Morgan $action');
    // The first text the paragraph lays out is the sender's name.
    TextSpan? first;
    body.text.visitChildren((span) {
      if (span is TextSpan && span.text != null) {
        first = span;
        return false;
      }
      return true;
    });
    final name = first!;
    expect(name.text, 'Morgan ');
    expect(name.style!.fontWeight, FontWeight.w500);
    expect(name.style!.fontStyle, FontStyle.normal);
    expect(body.text.style!.fontStyle, FontStyle.italic);
    expect(find.text('* River waves'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  macTest('column sizing leaves room for messages in a narrow window', (
    tester,
  ) async {
    await showConversation(tester);
    await tester.drag(
      getHandle(),
      const Offset(1000, 0),
      kind: PointerDeviceKind.mouse,
    );
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<MessageRow>(find.byType(MessageRow).first)
          .usernameColumnWidth,
      TimelineLayout.maxUsernameWidth,
    );
    tester.view.physicalSize = const Size(760, 600);
    await tester.pumpAndSettle();
    final row = tester.widget<MessageRow>(find.byType(MessageRow).first);
    final body = find.byKey(ValueKey('message-body-${row.message.id}'));
    expect(
      tester.getSize(body).width,
      greaterThanOrEqualTo(TimelineLayout.minMessageWidth),
    );
    expect(tester.takeException(), isNull);
  });

  macTest(
    'macOS scrollbars and fractional wheel deltas work over the resize divider',
    (tester) async {
      await showConversation(tester);
      final scroll = getScroll(tester);
      expect(
        find.descendant(
          of: getTimeline(),
          matching: find.byType(CupertinoScrollbar),
        ),
        findsOneWidget,
      );
      expect(scroll.position.physics, isA<BouncingScrollPhysics>());
      expect(
        (scroll.position.physics as BouncingScrollPhysics).decelerationRate,
        ScrollDecelerationRate.fast,
      );
      final position = tester.getCenter(getHandle());
      await tester.sendEventToBinding(
        PointerScrollEvent(
          position: position,
          scrollDelta: const Offset(0, -40.5),
        ),
      );
      await tester.pump();
      expect(scroll.position.pixels, closeTo(40.5, .01));
      await tester.sendEventToBinding(
        PointerScrollEvent(
          position: position,
          scrollDelta: const Offset(0, -.75),
        ),
      );
      await tester.pump();
      expect(scroll.position.pixels, closeTo(41.25, .01));
      expect(tester.takeException(), isNull);
    },
  );

  macTest('trackpad scrolling over the divider coasts after release', (
    tester,
  ) async {
    await showConversation(tester);
    final scroll = getScroll(tester);
    final point = tester.getCenter(getHandle());
    final trackpad = await tester.createGesture(
      kind: PointerDeviceKind.trackpad,
    );
    await trackpad.panZoomStart(point);
    for (var i = 1; i <= 5; i++) {
      await trackpad.panZoomUpdate(
        point,
        pan: Offset(0, i * 20),
        timeStamp: Duration(milliseconds: i * 16),
      );
      await tester.pump(const Duration(milliseconds: 16));
    }
    final during = scroll.position.pixels;
    expect(during, greaterThan(0));
    expect(scroll.position.maxScrollExtent, greaterThan(during + 200));
    await trackpad.panZoomEnd(timeStamp: const Duration(milliseconds: 96));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 32));
    expect(scroll.position.pixels, greaterThan(during));
    await tester.pumpAndSettle();
  });

  macTest('short conversations rubber-band and settle at the edge', (
    tester,
  ) async {
    await showConversation(tester, historySize: 3);
    final scroll = getScroll(tester);
    expect(scroll.position.maxScrollExtent, 0);
    final point = tester.getCenter(getTimeline()) + const Offset(80, 0);
    final trackpad = await tester.createGesture(
      kind: PointerDeviceKind.trackpad,
    );
    await trackpad.panZoomStart(point);
    await trackpad.panZoomUpdate(
      point,
      pan: const Offset(0, 70),
      timeStamp: const Duration(milliseconds: 40),
    );
    await tester.pump();
    expect(scroll.position.outOfRange, isTrue);
    await trackpad.panZoomEnd(timeStamp: const Duration(milliseconds: 80));
    await tester.pumpAndSettle();
    expect(scroll.position.pixels, closeTo(0, .1));
  });

  macTest('two-finger horizontal panning does not resize the name column', (
    tester,
  ) async {
    await showConversation(tester);
    final width = tester
        .widget<MessageRow>(find.byType(MessageRow).first)
        .usernameColumnWidth;
    final point = tester.getCenter(getHandle());
    final trackpad = await tester.createGesture(
      kind: PointerDeviceKind.trackpad,
    );
    await trackpad.panZoomStart(point);
    await trackpad.panZoomUpdate(
      point,
      pan: const Offset(100, 0),
      timeStamp: const Duration(milliseconds: 32),
    );
    await trackpad.panZoomEnd(timeStamp: const Duration(milliseconds: 64));
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<MessageRow>(find.byType(MessageRow).first)
          .usernameColumnWidth,
      width,
    );
  });

  macTest('incoming messages do not pull the reader back to the live end', (
    tester,
  ) async {
    final backend = await showConversation(tester);
    final scroll = getScroll(tester);
    scroll.position.jumpTo(150);
    await tester.pumpAndSettle();
    final viewport = tester.getRect(getTimeline());
    final row = tester
        .widgetList<MessageRow>(find.byType(MessageRow))
        .firstWhere((row) {
          final body = find.byKey(ValueKey('message-body-${row.message.id}'));
          return tester.getRect(body).overlaps(viewport);
        });
    final body = find.byKey(ValueKey('message-body-${row.message.id}'));
    final top = tester.getTopLeft(body).dy;
    await backend.sendText(
      '!preview-0:local.preview',
      'New message while reading',
    );
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(body).dy, closeTo(top, .5));
    expect(scroll.position.pixels, greaterThan(150));
    expect(find.text('Latest messages'), findsOneWidget);
  });

  macTest('a queued own message never becomes the first-unread marker', (
    tester,
  ) async {
    final backend = await showConversation(tester, historySize: 3);
    await backend.sendText('!preview-0:local.preview', 'Own pending message');
    try {
      await tester.pump();
      await tester.pump();
      final row = tester
          .widgetList<MessageRow>(find.byType(MessageRow))
          .singleWhere((row) => row.message.body == 'Own pending message');
      expect(row.message.eventId, isNull);
      expect(row.message.status, SendStatus.pending);
      expect(row.firstUnread, isFalse);
    } finally {
      await tester.pump(const Duration(milliseconds: 250));
      await tester.pumpAndSettle();
    }
  });
  macTest(
    'dragging a text selection beyond the viewport still scrolls history',
    (tester) async {
      await showConversation(tester, historySize: 220);
      final scroll = getScroll(tester).position;
      scroll.jumpTo(900);
      await tester.pumpAndSettle();
      final before = scroll.pixels;
      final viewport = tester.getRect(getTimeline());
      final row = tester
          .widgetList<MessageRow>(find.byType(MessageRow))
          .firstWhere((row) {
            final box = tester.getRect(
              find.byKey(ValueKey('message-body-${row.message.id}')),
            );
            return box.top > viewport.top + 20 &&
                box.bottom < viewport.bottom - 50;
          });
      final start =
          tester.getTopLeft(
            find.byKey(ValueKey('message-body-${row.message.id}')),
          ) +
          const Offset(8, 8);
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: start);
      await mouse.down(start);
      try {
        await mouse.moveTo(Offset(start.dx + 40, viewport.top - 30));
        for (var frame = 0; frame < 20; frame++) {
          await tester.pump(const Duration(milliseconds: 16));
        }
        expect(
          scroll.pixels,
          greaterThan(before + 10),
          reason:
              'Selection must keep Flutter’s scroll-aware selection handler.',
        );
      } finally {
        await mouse.up();
        await tester.pumpAndSettle();
      }
    },
  );

  macTest(
    'selection and copying still work after jumping into virtual history',
    (tester) async {
      await showConversation(tester);
      getScroll(tester).position.jumpTo(1900);
      await tester.pumpAndSettle();
      final viewport = tester.getRect(getTimeline());
      final visible = tester
          .widgetList<MessageRow>(find.byType(MessageRow))
          .firstWhere(
            (row) => tester
                .getRect(find.byKey(ValueKey('message-body-${row.message.id}')))
                .overlaps(viewport),
          );
      String? copied;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            copied = (call.arguments as Map)['text'] as String;
          }
          if (call.method == 'Clipboard.hasStrings') {
            return {'value': copied != null};
          }
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );
      final region = tester.state<SelectableRegionState>(
        find.byType(SelectableRegion),
      );
      region.selectAll(SelectionChangedCause.keyboard);
      await tester.pump();
      region.contextMenuButtonItems
          .singleWhere((item) => item.type == ContextMenuButtonType.copy)
          .onPressed!();
      await tester.pumpAndSettle();
      expect(copied, contains(visible.message.body));
      expect(tester.takeException(), isNull);
    },
  );
}
