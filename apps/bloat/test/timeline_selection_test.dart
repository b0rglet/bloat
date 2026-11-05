import 'package:flutter/gestures.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:bloat/features/timeline/timeline_selection.dart';

void main() {
  for (final reorder in [false, true]) {
    testWidgets(
      'copy keeps IRC rows and columns ordered${reorder ? ' through an active selection reorder/removal' : ''}',
      (tester) async {
        var ids = ['First', 'Second', 'Third'];
        late StateSetter change;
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
        await tester.pumpWidget(
          BloatApplication(
            home: CupertinoPageScaffold(
              child: StatefulBuilder(
                builder: (context, setState) {
                  change = setState;
                  return BloatSelectionArea(
                    child: TimelineSelection(
                      messageIds: ids,
                      child: Column(
                        children: [
                          for (final id in ids)
                            TimelineSelectionRow(
                              key: ValueKey(id),
                              messageId: id,
                              child: Row(
                                children: [
                                  Text('time-$id'),
                                  const SizedBox(width: 12),
                                  Text('name-$id'),
                                  const SizedBox(width: 12),
                                  Text('body-$id'),
                                ],
                              ),
                            ),
                        ],
                      ),
                    ),
                  );
                },
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final region = tester.state<SelectableRegionState>(
          find.byType(SelectableRegion),
        );
        region.selectAll(SelectionChangedCause.keyboard);
        await tester.pump();
        if (reorder) {
          change(() => ids = ['Third', 'Second', 'First']);
          await tester.pumpAndSettle();
          change(() => ids = ['Third', 'First']);
          await tester.pumpAndSettle();
        }
        region.contextMenuButtonItems
            .singleWhere((item) => item.type == ContextMenuButtonType.copy)
            .onPressed!();
        await tester.pumpAndSettle();
        final expected = [
          for (final id in ids) ...['time-$id', 'name-$id', 'body-$id'],
        ];
        var previous = -1;
        for (final text in expected) {
          final index = copied?.indexOf(text) ?? -1;
          expect(
            index,
            greaterThan(previous),
            reason: 'Copied rows must follow their timeline order, with each column beside its own body.',
          );
          previous = index;
        }
        if (reorder) expect(copied, isNot(contains('Second')));
        await tester.pumpWidget(const SizedBox.shrink());
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets('mouse selection crosses message rows and copies their bodies', (
    tester,
  ) async {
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
    await tester.pumpWidget(
      const BloatApplication(
        home: CupertinoPageScaffold(
          child: BloatSelectionArea(
            child: TimelineSelection(
              messageIds: ['first', 'second'],
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  TimelineSelectionRow(
                    messageId: 'first',
                    child: Text('First message'),
                  ),
                  SizedBox(height: 12),
                  TimelineSelectionRow(
                    messageId: 'second',
                    child: Text('Second message'),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final first = tester.getRect(find.text('First message')),
        second = tester.getRect(find.text('Second message'));
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: first.centerLeft);
    await mouse.down(first.centerLeft);
    await mouse.moveTo(second.centerRight + const Offset(1, 0));
    await mouse.up();
    await tester.pumpAndSettle();
    tester
        .state<SelectableRegionState>(find.byType(SelectableRegion))
        .contextMenuButtonItems
        .singleWhere((item) => item.type == ContextMenuButtonType.copy)
        .onPressed!();
    await tester.pumpAndSettle();
    expect(copied, contains('First message'));
    expect(copied, contains('Second message'));
    expect(copied!.indexOf('First'), lessThan(copied!.indexOf('Second')));
  });
}
