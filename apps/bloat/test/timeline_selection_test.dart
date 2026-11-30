import 'package:flutter/gestures.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/features/media/attachment_view.dart';
import 'package:bloat/features/timeline/irc_message_row.dart';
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

  testWidgets(
    'copied rows keep their columns and messages apart and leave out controls',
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
      tester.view.physicalSize = const Size(900, 600);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final messages = [
        ChatMessage(
          id: 'first',
          eventId: r'$first',
          senderId: '@peer:test',
          senderName: 'Peer',
          body: 'First body\nwith a second line',
          timestamp: DateTime(2026),
          reactions: const [MessageReaction(key: '👍', count: 3)],
          threadReplyCount: 2,
        ),
        ChatMessage(
          id: 'second',
          transactionId: 'txn',
          senderId: '@me:test',
          senderName: 'Me',
          body: 'Second body',
          timestamp: DateTime(2026, 1, 1, 0, 1),
          isOwn: true,
          status: SendStatus.failed,
          editStatus: SendStatus.pending,
        ),
        ChatMessage(
          id: 'third',
          eventId: r'$third',
          senderId: '@peer:test',
          senderName: 'Peer',
          body: 'report.pdf',
          timestamp: DateTime(2026, 1, 1, 0, 2),
          attachment: const Attachment(
            name: 'report.pdf',
            mime: 'application/pdf',
            size: 12288,
            image: false,
            encrypted: false,
          ),
        ),
      ];
      await tester.pumpWidget(
        BloatApplication(
          home: CupertinoPageScaffold(
            child: BloatSelectionArea(
              child: TimelineSelection(
                messageIds: [for (final message in messages) message.id],
                child: Column(
                  children: [
                    for (final message in messages)
                      TimelineSelectionRow(
                        key: ValueKey(message.id),
                        messageId: message.id,
                        child: MessageRow(
                          message: message,
                          usernameColumnWidth: 120,
                          onOpenThread: () {},
                          onReaction: (_) {},
                          onRetry: message.isOwn ? () {} : null,
                          attachmentView: message.attachment == null
                              ? null
                              : AttachmentView(
                                  attachment: message.attachment!,
                                  status: message.status,
                                  autoPreview: false,
                                  load: () async => Uint8List(0),
                                ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      for (final control in [
        '2 replies in thread',
        '👍 3',
        'Edit queued',
        'Send failed',
        'Retry send',
        '12.0 KiB',
        'Save…',
      ]) {
        expect(find.text(control), findsOneWidget, reason: control);
      }
      String timestamp(String id) => tester
          .widget<Text>(
            find.descendant(
              of: find.byKey(ValueKey('timestamp-column-$id')),
              matching: find.byType(Text),
            ),
          )
          .data!;
      final region = tester.state<SelectableRegionState>(
        find.byType(SelectableRegion),
      );
      region.selectAll(SelectionChangedCause.keyboard);
      await tester.pump();
      region.contextMenuButtonItems
          .singleWhere((item) => item.type == ContextMenuButtonType.copy)
          .onPressed!();
      await tester.pumpAndSettle();
      expect(
        copied,
        '${timestamp('first')}\tPeer\tFirst body\nwith a second line\n'
        '${timestamp('second')}\tMe\tSecond body\n'
        '${timestamp('third')}\tPeer\treport.pdf',
      );
    },
    // The desktop IRC layout: timestamp, name and body side by side.
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );

  testWidgets('attachment notices stay out of a copied selection', (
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
      BloatApplication(
        home: CupertinoPageScaffold(
          child: BloatSelectionArea(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('clip.ogg'),
                AttachmentView(
                  attachment: const Attachment(
                    name: 'clip.ogg',
                    mime: 'audio/x-bloat-test',
                    size: 2048,
                    image: false,
                    encrypted: false,
                  ),
                  status: SendStatus.sent,
                  autoPreview: false,
                  load: () async => Uint8List(0),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('Playback'), findsOneWidget);
    final region = tester.state<SelectableRegionState>(
      find.byType(SelectableRegion),
    );
    region.selectAll(SelectionChangedCause.keyboard);
    await tester.pump();
    region.contextMenuButtonItems
        .singleWhere((item) => item.type == ContextMenuButtonType.copy)
        .onPressed!();
    await tester.pumpAndSettle();
    expect(copied, 'clip.ogg');
  });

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
