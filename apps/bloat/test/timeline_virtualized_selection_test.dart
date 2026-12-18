import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/features/timeline/conversation_view.dart';
import 'package:bloat/features/timeline/timeline_layout.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'chat_controller_test.dart' show firstRoom;
import 'workspace_controller_test.dart' show WorkspaceTestBackend;

ChatMessage message(int index, {String? body}) => ChatMessage(
  id: 'selection-row-$index',
  eventId: '\$selection-event-$index',
  senderId: '@peer:test',
  senderName: 'Peer',
  body:
      body ??
      'Unique marker row ${index.toString().padLeft(3, '0')} with enough text to select across history.',
  timestamp: DateTime(2026),
);

class SelectionFixture {
  SelectionFixture(this.controller, this.backend, this.layout);
  final ChatController controller;
  final WorkspaceTestBackend backend;
  final TimelineLayout layout;
  var sequence = 0;
  void update(List<ChatMessage> messages) {
    backend.timelines[controller.timelineGeneration]!.add(
      TimelineBatch(
        subscriptionId: controller.timelineGeneration,
        sequence: sequence++,
        messages: messages,
        readStartKnown: true,
      ),
    );
  }
}

Future<SelectionFixture> conversation(
  WidgetTester tester, {
  int count = 100,
}) async {
  tester.view.physicalSize = const Size(800, 600);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final backend = WorkspaceTestBackend();
  final controller = ChatController(backend)..start();
  await controller.selectRoom(firstRoom);
  final fixture = SelectionFixture(controller, backend, TimelineLayout());
  fixture.update(List.generate(count, message));
  await tester.pump();
  await tester.pumpWidget(
    BloatApplication(
      home: Center(
        child: SizedBox(
          width: 650,
          height: 350,
          child: ValueListenableBuilder<TimelineState>(
            valueListenable: controller.timeline,
            builder: (_, state, _) => ConversationView(
              controller: controller,
              state: state,
              layout: fixture.layout,
              showHeader: false,
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  addTearDown(() async {
    await tester.pumpWidget(const SizedBox());
    await tester.runAsync(controller.dispose);
    fixture.layout.dispose();
  });
  return fixture;
}

ScrollPosition scrollOf(WidgetTester tester) => tester
    .state<ScrollableState>(
      find
          .descendant(
            of: find.byKey(const ValueKey('timeline-viewport')),
            matching: find.byType(Scrollable),
          )
          .first,
    )
    .position;

SelectableRegionState regionOf(WidgetTester tester) =>
    tester.state<SelectableRegionState>(find.byType(SelectableRegion));

Finder visibleBody(WidgetTester tester) {
  final viewport = tester.getRect(
    find.byKey(const ValueKey('timeline-viewport')),
  );
  for (final row in tester.widgetList<MessageRow>(find.byType(MessageRow))) {
    final body = find.byKey(ValueKey('message-body-${row.message.id}'));
    if (viewport.deflate(10).contains(tester.getCenter(body))) return body;
  }
  throw StateError('No message body has a visible selection target.');
}

Future<void> command(
  WidgetTester tester,
  LogicalKeyboardKey key, {
  bool pump = true,
}) async {
  await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
  await tester.sendKeyEvent(key);
  await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
  if (pump) await tester.pumpAndSettle();
}

void main() {
  String? copied;
  setUp(() {
    copied = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
          if (call.method == 'Clipboard.setData') {
            copied = (call.arguments as Map)['text'] as String;
          }
          if (call.method == 'Clipboard.hasStrings') {
            return {'value': copied != null};
          }
          return null;
        });
  });
  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null);
  });
  void macTest(String name, WidgetTesterCallback body) => testWidgets(
    name,
    body,
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );

  testWidgets(
    'right-click offers the selected fragment only over selected text',
    (tester) async {
      await conversation(tester);
      final body = visibleBody(tester);
      final paragraph = tester.renderObject<RenderParagraph>(
        find.descendant(of: body, matching: find.byType(RichText)),
      );
      Offset caret(int offset) => paragraph.localToGlobal(
        paragraph.getOffsetForCaret(TextPosition(offset: offset), Rect.zero) +
            const Offset(1, 8),
      );
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: caret(0));
      addTearDown(mouse.removePointer);
      Future<void> select() async {
        await mouse.down(caret(1));
        await mouse.moveTo(caret(4));
        await mouse.up();
        await tester.pumpAndSettle();
      }

      Future<void> open(int offset, {bool hold = false}) async {
        final secondary = await tester.startGesture(
          caret(offset),
          kind: PointerDeviceKind.mouse,
          buttons: kSecondaryMouseButton,
        );
        if (hold) await tester.pump(const Duration(milliseconds: 200));
        await secondary.up();
        await secondary.removePointer();
        await tester.pumpAndSettle();
        expect(find.text('Copy text'), findsOneWidget);
        expect(
          find.byType(CupertinoAdaptiveTextSelectionToolbar),
          findsNothing,
        );
      }

      for (final hold in [false, true]) {
        await select();
        await open(3, hold: hold);
        expect(find.text('Copy selection').hitTestable(), findsOneWidget);
        await tester.tap(find.text('Copy selection'));
        await tester.pumpAndSettle();
        expect(copied, 'niq');
        expect(find.text('Copy selection'), findsNothing);
        copied = null;
        await tester.pump(const Duration(milliseconds: 500));
      }
      await select();
      await open(11);
      expect(find.text('Copy selection'), findsNothing);
      await tester.tap(find.text('Copy text'));
      await tester.pumpAndSettle();
      expect(copied, startsWith('Unique marker row'));
    },
    variant: TargetPlatformVariant({
      TargetPlatform.macOS,
      TargetPlatform.windows,
      TargetPlatform.linux,
    }),
  );

  macTest('right-click and keyboard copy agree across virtualized IRC rows', (
    tester,
  ) async {
    await conversation(tester);
    final body = visibleBody(tester);
    await tester.tap(body, kind: PointerDeviceKind.mouse);
    await command(tester, LogicalKeyboardKey.keyA);
    await command(tester, LogicalKeyboardKey.keyC);
    final keyboardCopy = copied;
    expect(keyboardCopy, contains('row 000'));
    expect(keyboardCopy, contains('row 099'));
    copied = null;
    final paragraph = tester.renderObject<RenderParagraph>(
      find.descendant(of: body, matching: find.byType(RichText)),
    );
    await tester.tapAt(
      paragraph.localToGlobal(const Offset(8, 8)),
      kind: PointerDeviceKind.mouse,
      buttons: kSecondaryMouseButton,
    );
    await tester.pumpAndSettle();
    expect(find.text('Copy selection').hitTestable(), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(copied, keyboardCopy);
  });

  macTest(
    'actual drag autoscroll retains every selected row and releases it on clear',
    (tester) async {
      final fixture = await conversation(tester);
      final scroll = scrollOf(tester)..jumpTo(400);
      await tester.pumpAndSettle();
      final viewport = tester.getRect(
        find.byKey(const ValueKey('timeline-viewport')),
      );
      final source = tester
          .widgetList<MessageRow>(find.byType(MessageRow))
          .firstWhere((row) {
            final rect = tester.getRect(
              find.byKey(ValueKey('message-body-${row.message.id}')),
            );
            return rect.bottom > viewport.top + viewport.height / 2 &&
                rect.bottom < viewport.bottom - 20;
          });
      final paragraph = tester.renderObject<RenderParagraph>(
        find.descendant(
          of: find.byKey(ValueKey('message-body-${source.message.id}')),
          matching: find.byType(RichText),
        ),
      );
      final start = paragraph.localToGlobal(
        paragraph.getOffsetForCaret(
              TextPosition(offset: source.message.body.length),
              Rect.zero,
            ) +
            const Offset(-1, 8),
      );
      final sourceMarker = RegExp(r'row \d{3}')
          .firstMatch(source.message.body)!
          .group(0)!;
      final before = scroll.pixels;
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: start);
      await mouse.down(start);
      await tester.pump(const Duration(milliseconds: 16));
      await mouse.moveTo(Offset(viewport.right - 40, viewport.top - 40));
      for (var frame = 0; frame < 120; frame++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      await mouse.up();
      await tester.pumpAndSettle();
      expect(scroll.pixels - before, greaterThan(viewport.height));
      expect(
        find.byKey(ValueKey('message-body-${source.message.id}')),
        findsOneWidget,
      );
      final edited = int.parse(source.message.id.split('-').last) - 2;
      fixture.update([
        for (var index = 0; index < 100; index++)
          message(
            index,
            body: index == edited
                ? 'Updated selected row ${edited.toString().padLeft(3, '0')}'
                : null,
          ),
      ]);
      await tester.pumpAndSettle();
      regionOf(tester).contextMenuButtonItems
          .singleWhere((item) => item.type == ContextMenuButtonType.copy)
          .onPressed!();
      await tester.pumpAndSettle();
      expect(copied, contains(sourceMarker));
      expect(copied, contains('Updated selected row'));
      final markers = RegExp(r'row (\d{3})')
          .allMatches(copied!)
          .map((m) => int.parse(m.group(1)!))
          .toList();
      expect(markers.length, greaterThan(8));
      expect(
        markers,
        List.generate(
          markers.last - markers.first + 1,
          (i) => markers.first + i,
        ),
      );
      expect(copied, isNot(contains('Load earlier messages')));
      regionOf(tester).clearSelection();
      await tester.pumpAndSettle();
      expect(find.byType(MessageRow).evaluate().length, lessThan(20));
      expect(
        find.byKey(ValueKey('message-body-${source.message.id}')),
        findsNothing,
      );
      await mouse.removePointer();
    },
  );

  macTest(
    'keyboard select all copies the complete bounded window and collapse restores virtualization',
    (tester) async {
      final fixture = await conversation(tester, count: 500);
      expect(fixture.controller.timeline.value.messages, hasLength(500));
      expect(find.byType(MessageRow).evaluate().length, lessThan(20));
      final body = visibleBody(tester);
      await tester.tap(body, kind: PointerDeviceKind.mouse);
      await command(tester, LogicalKeyboardKey.keyA, pump: false);
      await command(tester, LogicalKeyboardKey.keyC);
      expect(copied, contains('row 000'));
      expect(copied, contains('row 499'));
      expect(RegExp(r'row \d{3}').allMatches(copied!), hasLength(500));
      expect(copied, isNot(contains('Load earlier messages')));
      await tester.pump(const Duration(milliseconds: 500));
      await tester.tap(body, kind: PointerDeviceKind.mouse);
      await tester.pumpAndSettle();
      expect(find.byType(MessageRow).evaluate().length, lessThan(20));
      expect(tester.takeException(), isNull);
    },
  );

  macTest(
    'selected identities survive edits/removal while new outside messages stay unselected',
    (tester) async {
      final fixture = await conversation(tester);
      await tester.tap(visibleBody(tester));
      await command(tester, LogicalKeyboardKey.keyA);
      fixture.update([
        for (var index = 1; index < 100; index++)
          message(index, body: index == 50 ? 'Updated selected row 050' : null),
        message(100, body: 'New outside selection'),
      ]);
      await tester.pumpAndSettle();
      await command(tester, LogicalKeyboardKey.keyC);
      expect(copied, isNot(contains('row 000')));
      expect(copied, contains('Updated selected row 050'));
      expect(copied, isNot(contains('New outside selection')));
      expect(RegExp(r'row \d{3}').allMatches(copied!), hasLength(99));
      fixture.update(List.generate(500, (index) => message(index + 100)));
      await tester.pumpAndSettle();
      expect(find.byType(MessageRow).evaluate().length, lessThan(20));
      expect(
        regionOf(tester).contextMenuButtonItems
            .where((item) => item.type == ContextMenuButtonType.copy),
        isEmpty,
      );
      expect(tester.takeException(), isNull);
    },
  );

  macTest('pending keyboard copy cannot include a replacement empty-state UI', (
    tester,
  ) async {
    final fixture = await conversation(tester);
    final visible = tester.widget<MessageRow>(find.byType(MessageRow).first);
    await tester.tap(
      find.byKey(ValueKey('message-body-${visible.message.id}')),
      kind: PointerDeviceKind.mouse,
    );
    await command(tester, LogicalKeyboardKey.keyA, pump: false);
    await command(tester, LogicalKeyboardKey.keyC, pump: false);
    fixture.update(const []);
    await tester.pumpAndSettle();
    expect(find.byType(MessageRow), findsNothing);
    expect(copied, isNull);
    expect(tester.takeException(), isNull);
  });

  macTest(
    'a small mouse selection keeps a distant scroll gap virtualized and copies unchanged',
    (tester) async {
      await conversation(tester, count: 500);
      final viewport = tester.getRect(
        find.byKey(const ValueKey('timeline-viewport')),
      );
      final source = tester
          .widgetList<MessageRow>(find.byType(MessageRow))
          .firstWhere((row) {
            final rect = tester.getRect(
              find.byKey(ValueKey('message-body-${row.message.id}')),
            );
            return rect.top > viewport.top + 10 &&
                rect.bottom < viewport.bottom - 10;
          });
      final paragraph = tester.renderObject<RenderParagraph>(
        find.descendant(
          of: find.byKey(ValueKey('message-body-${source.message.id}')),
          matching: find.byType(RichText),
        ),
      );
      Offset caret(int offset) => paragraph.localToGlobal(
        paragraph.getOffsetForCaret(TextPosition(offset: offset), Rect.zero) +
            const Offset(1, 8),
      );
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: caret(0));
      await mouse.down(caret(0));
      await mouse.moveTo(caret(12));
      await mouse.up();
      await tester.pumpAndSettle();
      await command(tester, LogicalKeyboardKey.keyC);
      final selected = copied;
      expect(selected, isNotEmpty);
      final scroll = scrollOf(tester);
      scroll.jumpTo(scroll.maxScrollExtent - 400);
      await tester.pumpAndSettle();
      expect(
        find.byKey(ValueKey('message-body-${source.message.id}')),
        findsOneWidget,
      );
      expect(find.byType(MessageRow).evaluate().length, lessThan(20));
      await command(tester, LogicalKeyboardKey.keyC);
      expect(copied, selected);
      regionOf(tester).clearSelection();
      await tester.pumpAndSettle();
      expect(
        find.byKey(ValueKey('message-body-${source.message.id}')),
        findsNothing,
      );
      await mouse.removePointer();
    },
  );
}
