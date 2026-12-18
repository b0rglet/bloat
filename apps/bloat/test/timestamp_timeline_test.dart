import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/appearance.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/features/timeline/conversation_view.dart';
import 'package:bloat/features/timeline/timeline_layout.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'chat_controller_test.dart' show firstRoom;
import 'workspace_controller_test.dart' show WorkspaceTestBackend;

ChatMessage _message(
  int index, {
  bool known = true,
  DateTime? timestamp,
  String sender = 'Peer',
}) => ChatMessage(
  id: 'timestamp-row-$index',
  eventId: '\$timestamp-event-$index',
  senderId: '@peer:test',
  senderName: sender,
  body: 'Message ${index.toString().padLeft(3, '0')}',
  timestamp: timestamp ?? DateTime(2025, 10, index + 1, 13, 10, 37),
  timestampKnown: known,
);

class _TimelineFixture {
  _TimelineFixture(this.tester, {this.width = 900});
  final WidgetTester tester;
  final backend = WorkspaceTestBackend();
  late final controller = ChatController(backend);
  final layout = TimelineLayout();
  var preferences = const AppearancePreferences();
  double width;
  late StateSetter rebuild;
  var sequence = 0;

  Future<void> open(List<ChatMessage> messages) async {
    tester.view.physicalSize = const Size(1000, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(controller.dispose);
      layout.dispose();
    });
    controller.start();
    await controller.selectRoom(firstRoom);
    publish(messages);
    await tester.pump();
    await tester.pumpWidget(
      StatefulBuilder(
        builder: (context, setState) {
          rebuild = setState;
          return BloatApplication(
            theme: bloatTheme(Brightness.dark, preferences: preferences),
            home: Center(
              child: SizedBox(
                width: width,
                height: 350,
                child: ValueListenableBuilder<TimelineState>(
                  valueListenable: controller.timeline,
                  builder: (_, state, _) => ConversationView(
                    controller: controller,
                    state: state,
                    layout: layout,
                    showHeader: false,
                  ),
                ),
              ),
            ),
          );
        },
      ),
    );
    await tester.pumpAndSettle();
  }

  void publish(List<ChatMessage> messages) {
    backend.timelines[controller.timelineGeneration]!.add(
      TimelineBatch(
        subscriptionId: controller.timelineGeneration,
        sequence: sequence++,
        messages: messages,
        readStartKnown: true,
      ),
    );
  }

  Future<void> configure({
    double? width,
    AppearancePreferences? preferences,
  }) async {
    rebuild(() {
      if (width != null) this.width = width;
      if (preferences != null) this.preferences = preferences;
    });
    await tester.pumpAndSettle();
  }

  Finder get viewport => find.byKey(const ValueKey('timeline-viewport'));
  ScrollPosition get scroll => tester
      .state<ScrollableState>(
        find.descendant(of: viewport, matching: find.byType(Scrollable)).first,
      )
      .position;
  Finder body(String id) => find.byKey(ValueKey('message-body-$id'));
  Finder timestamp(String id) => find.byKey(ValueKey('timestamp-column-$id'));
  Finder name(String id) => find.byKey(ValueKey('username-column-$id'));
  String timestampText(String id) => tester
      .widget<Text>(
        find.descendant(of: timestamp(id), matching: find.byType(Text)),
      )
      .data!;

  void expectTimestampFits(String id) {
    final bounds = tester.getRect(timestamp(id));
    final clip = tester.getRect(viewport);
    final text = tester.renderObject<RenderParagraph>(
      find.descendant(of: timestamp(id), matching: find.byType(RichText)),
    );
    expect(text.didExceedMaxLines, isFalse);
    expect(
      text
          .getBoxesForSelection(
            TextSelection(
              baseOffset: 0,
              extentOffset: text.text.toPlainText().length,
            ),
          )
          .every((box) => box.right <= bounds.width + .01),
      isTrue,
    );
    expect(bounds.left, greaterThanOrEqualTo(clip.left));
    expect(bounds.right, lessThanOrEqualTo(clip.right));
  }

  ChatMessage get anchor {
    final saved = controller.workspace.scrollAnchors[firstRoom.id]!;
    return controller.timeline.value.messages.singleWhere(
      (message) =>
          message.eventId == saved.eventId || message.id == saved.messageId,
    );
  }
}

void main() {
  testWidgets('timestamps remain readable on plain and highlighted rows', (
    tester,
  ) async {
    for (final palette in BloatPalette.values) {
      final preferences = AppearancePreferences(palette: palette);
      final theme = BloatThemeData(
        glass: bloatGlassTheme(preferences),
        preferences: preferences,
      );
      await tester.pumpWidget(
        BloatApplication(
          theme: theme,
          home: CupertinoPageScaffold(
            child: Column(
              children: [
                for (var index = 0; index <= 1; index++)
                  MessageRow(
                    message: _message(index),
                    usernameColumnWidth: 120,
                    onDismissSearchResult: index == 1 ? () {} : null,
                  ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      for (var index = 0; index <= 1; index++) {
        final background = index == 0
            ? theme.colors.background
            : theme.colors.selection;
        final timestamp = tester.widget<Text>(
          find.descendant(
            of: find.byKey(ValueKey('timestamp-column-timestamp-row-$index')),
            matching: find.byType(Text),
          ),
        );
        final ink = Color.alphaBlend(timestamp.style!.color!, background);
        final a = ink.computeLuminance() + .05;
        final b = background.computeLuminance() + .05;
        expect(
          a > b ? a / b : b / a,
          greaterThanOrEqualTo(4.5),
          reason: '${palette.label} row $index',
        );
      }
    }
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  void macTest(String name, WidgetTesterCallback body) => testWidgets(
    name,
    body,
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );

  testWidgets(
    'iOS keeps the time next to the sender and wraps a crowded header',
    (tester) async {
      final fixture = _TimelineFixture(tester, width: 700);
      final short = _message(0);
      final long = _message(
        1,
        sender: 'A long display name for a narrow conversation pane',
      );
      await fixture.open([short, long]);
      final label = tester.getRect(find.text('Peer'));
      final time = tester.getRect(fixture.timestamp(short.id));
      expect(time.left - label.right, closeTo(8, .1));
      expect(time.center.dy, closeTo(label.center.dy, 1));
      await fixture.configure(width: 260);
      expect(
        tester.getTopLeft(fixture.timestamp(long.id)).dy,
        greaterThanOrEqualTo(tester.getBottomLeft(fixture.name(long.id)).dy),
      );
      fixture.expectTimestampFits(long.id);
      expect(tester.takeException(), isNull);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.iOS),
  );

  macTest(
    'wide and narrow conversations display full timestamps and aligned columns',
    (tester) async {
      final fixture = _TimelineFixture(tester);
      await fixture.open(List.generate(4, _message));
      for (final clock in [
        ClockFormat.twentyFourHour,
        ClockFormat.twelveHour,
      ]) {
        for (final width in [900.0, 350.0]) {
          await fixture.configure(
            width: width,
            preferences: fixture.preferences.copyWith(clockFormat: clock),
          );
          final rows = tester
              .widgetList<MessageRow>(find.byType(MessageRow))
              .toList();
          expect(rows, hasLength(4));
          final stacked = width == 350;
          expect(rows.map((row) => row.timestampLayout!.stacked).toSet(), {
            stacked,
          });
          expect(
            rows.map((row) => row.timestampLayout!.width).toSet(),
            hasLength(1),
          );
          final time = clock == ClockFormat.twentyFourHour
              ? '13:10:37'
              : '1:10:37 PM';
          for (var index = 0; index < 4; index++) {
            final id = 'timestamp-row-$index';
            expect(
              fixture.timestampText(id),
              '2025-10-0${index + 1}${stacked ? '\n' : ' '}$time',
            );
            final stamp = tester.getRect(fixture.timestamp(id));
            final name = tester.getRect(fixture.name(id));
            final body = tester.getRect(fixture.body(id));
            fixture.expectTimestampFits(id);
            expect(name.left, closeTo(stamp.right, .01));
            expect(
              body.left,
              closeTo(name.right + TimelineLayout.separatorWidth, .01),
            );
            expect(
              tester
                  .getRect(find.byKey(const ValueKey('username-column-resize')))
                  .left,
              closeTo(name.right, .01),
            );
          }
          expect(tester.takeException(), isNull);
        }
      }
    },
  );

  macTest('wide years remain fully visible in wide and narrow conversations', (
    tester,
  ) async {
    final fixture = _TimelineFixture(tester);
    await fixture.open([
      _message(
        0,
        timestamp: DateTime(200000, 10, 1, 13, 10, 37),
      ).copyWith(body: 'Hi'),
      _message(1).copyWith(body: 'Hello'),
    ]);
    for (final width in [900.0, 350.0]) {
      await fixture.configure(width: width);
      final stacked = width == 350;
      expect(
        fixture.timestampText('timestamp-row-0'),
        '200000-10-01${stacked ? '\n' : ' '}13:10:37',
      );
      fixture.expectTimestampFits('timestamp-row-0');
      fixture.expectTimestampFits('timestamp-row-1');
      expect(
        tester.getRect(fixture.name('timestamp-row-0')).left,
        tester.getRect(fixture.name('timestamp-row-1')).left,
      );
      expect(tester.takeException(), isNull);
    }
  });

  macTest(
    'large text in a narrow conversation keeps complete timestamps without overflow',
    (tester) async {
      tester.platformDispatcher.textScaleFactorTestValue = 2;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      final fixture = _TimelineFixture(tester, width: 350)
        ..preferences = const AppearancePreferences(messageTextSize: 22);
      await fixture.open([_message(0).copyWith(body: 'Hi')]);
      expect(fixture.timestampText('timestamp-row-0'), '2025-10-01\n13:10:37');
      fixture.expectTimestampFits('timestamp-row-0');
      expect(tester.takeException(), isNull);
    },
  );

  macTest(
    'timestamp preference changes preserve the reader anchor and latest follow',
    (tester) async {
      final fixture = _TimelineFixture(tester, width: 350);
      final messages = List.generate(120, _message);
      await fixture.open(messages);
      fixture.scroll.jumpTo(900);
      await tester.pumpAndSettle();
      final anchor = fixture.anchor;
      final top = tester.getTopLeft(fixture.body(anchor.id)).dy;
      await fixture.configure(
        preferences: fixture.preferences.copyWith(
          showMessageDates: false,
          showMessageSeconds: false,
          clockFormat: ClockFormat.twelveHour,
        ),
      );
      expect(tester.getTopLeft(fixture.body(anchor.id)).dy, closeTo(top, .5));
      expect(fixture.timestampText(anchor.id), '1:10 PM');
      expect(fixture.scroll.pixels, greaterThan(0));

      fixture.scroll.jumpTo(0);
      await tester.pumpAndSettle();
      await fixture.configure(preferences: const AppearancePreferences());
      fixture.publish([...messages, _message(120)]);
      await tester.pumpAndSettle();
      expect(fixture.scroll.pixels, closeTo(0, .01));
      expect(fixture.body('timestamp-row-120').hitTestable(), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  macTest(
    'stacked timestamps copy in row order and selection survives format changes',
    (tester) async {
      String? copied;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            copied = (call.arguments as Map)['text'] as String;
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
      final fixture = _TimelineFixture(tester, width: 350);
      await fixture.open(List.generate(4, _message));
      final region = tester.state<SelectableRegionState>(
        find.byType(SelectableRegion),
      );
      region.selectAll(SelectionChangedCause.keyboard);
      await tester.pumpAndSettle();
      for (final changed in [false, true]) {
        if (changed) {
          await fixture.configure(
            preferences: fixture.preferences.copyWith(
              showMessageSeconds: false,
              clockFormat: ClockFormat.twelveHour,
            ),
          );
        }
        region.contextMenuButtonItems
            .singleWhere((item) => item.type == ContextMenuButtonType.copy)
            .onPressed!();
        await tester.pumpAndSettle();
        var previous = -1;
        for (var index = 0; index < 4; index++) {
          for (final fragment in [
            '2025-10-0${index + 1}',
            changed ? '1:10 PM' : '13:10:37',
            'Peer',
            'Message ${index.toString().padLeft(3, '0')}',
          ]) {
            final position = copied!.indexOf(fragment, previous + 1);
            expect(position, greaterThan(previous), reason: copied);
            previous = position;
          }
        }
        expect(RegExp('Message [0-9]{3}').allMatches(copied!), hasLength(4));
        expect(tester.takeException(), isNull);
      }
    },
  );

  macTest(
    'unknown timestamps stay honest and remeasure when the date becomes known',
    (tester) async {
      final fixture = _TimelineFixture(tester, width: 350);
      await fixture.open([_message(0, known: false).copyWith(body: 'Hi')]);
      expect(fixture.timestampText('timestamp-row-0'), '--:--');
      final before = tester.getSize(find.byType(MessageRow)).height;
      fixture.publish([_message(0).copyWith(body: 'Hi')]);
      await tester.pumpAndSettle();
      expect(fixture.timestampText('timestamp-row-0'), '2025-10-01\n13:10:37');
      expect(
        tester.getSize(find.byType(MessageRow)).height,
        greaterThan(before),
      );
      fixture.publish([_message(0, known: false).copyWith(body: 'Hi')]);
      await tester.pumpAndSettle();
      expect(fixture.timestampText('timestamp-row-0'), '--:--');
      expect(
        tester.getSize(find.byType(MessageRow)).height,
        closeTo(before, .01),
      );
      expect(tester.takeException(), isNull);
    },
  );
}
