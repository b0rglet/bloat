import 'dart:io';

import 'package:flutter/gestures.dart';

import 'package:bloat/app/bloat_app.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/preview_backend.dart';
import 'package:bloat/features/timeline/irc_message_row.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  for (final choose in [false, true]) {
    testWidgets(
      'menu pointer dismissal clears its opener highlight ($choose)',
      (tester) async {
        final original = FocusManager.instance.highlightStrategy;
        FocusManager.instance.highlightStrategy =
            FocusHighlightStrategy.alwaysTraditional;
        addTearDown(() => FocusManager.instance.highlightStrategy = original);
        var selected = 0, cancelled = 0;
        await tester.pumpWidget(
          BloatApplication(
            home: Center(
              child: BloatMenuButton<int>(
                key: const ValueKey('test-menu'),
                icon: const Icon(CupertinoIcons.ellipsis),
                onSelected: (_) => selected++,
                onCanceled: () => cancelled++,
                itemBuilder: (_) => [
                  const BloatMenuItem(value: 1, child: Text('One action')),
                ],
              ),
            ),
          ),
        );
        final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
        final menu = find.byKey(const ValueKey('test-menu'));
        await mouse.addPointer(location: tester.getCenter(menu));
        await mouse.down(tester.getCenter(menu));
        await mouse.up();
        await tester.pumpAndSettle();
        final point = choose
            ? tester.getCenter(find.text('One action'))
            : const Offset(1, 1);
        await mouse.moveTo(point);
        await mouse.down(point);
        await mouse.up();
        await mouse.moveTo(const Offset(1, 1));
        await tester.pumpAndSettle();
        final decoration =
            tester
                    .widget<DecoratedBox>(
                      find
                          .descendant(
                            of: menu,
                            matching: find.byType(DecoratedBox),
                          )
                          .first,
                    )
                    .decoration
                as BoxDecoration;
        expect(decoration.border, isNull);
        expect(decoration.color?.a ?? 0, 0);
        expect(selected, choose ? 1 : 0);
        expect(cancelled, choose ? 0 : 1);
        await mouse.removePointer();
        await tester.pumpWidget(const SizedBox());
      },
    );
  }
  testWidgets('linked and unread message rows never paint an accent wash', (
    tester,
  ) async {
    await tester.pumpWidget(
      BloatApplication(
        home: CupertinoPageScaffold(
          child: MessageRow(
            message: ChatMessage(
              id: 'linked',
              eventId: r'$linked',
              senderId: '@peer:test',
              senderName: 'Peer',
              body: 'A linked message',
              timestamp: DateTime(2026),
            ),
            usernameColumnWidth: 120,
            targeted: true,
            firstUnread: true,
          ),
        ),
      ),
    );
    final box = tester.widget<ColoredBox>(
      find.byKey(const ValueKey(r'target-message-$linked')),
    );
    expect(box.color, CupertinoColors.transparent);
    final marker = find.byKey(const ValueKey(r'first-unread-$linked'));
    expect(
      find.descendant(of: marker, matching: find.text('New messages')),
      findsOneWidget,
    );
    expect(
      tester.getBottomLeft(marker).dy,
      lessThanOrEqualTo(
        tester
            .getTopLeft(find.byKey(const ValueKey(r'target-message-$linked')))
            .dy,
      ),
    );
  });

  testWidgets('an unsent local echo cannot become a navigation highlight', (
    tester,
  ) async {
    await tester.pumpWidget(
      BloatApplication(
        home: CupertinoPageScaffold(
          child: MessageRow(
            message: ChatMessage(
              id: 'local',
              senderId: '@self:test',
              senderName: 'You',
              body: 'Queued text',
              timestamp: DateTime(2026),
              isOwn: true,
              status: SendStatus.pending,
            ),
            usernameColumnWidth: 120,
            targeted: true,
          ),
        ),
      ),
    );
    expect(find.byKey(const ValueKey('target-message-null')), findsNothing);
    expect(find.text('Queued'), findsOneWidget);
  });

  testWidgets('room changes never flash a start-of-conversation caption', (
    tester,
  ) async {
    await tester.pumpWidget(BloatApp(initialBackend: PreviewBackend()));
    await tester.pumpAndSettle();
    for (final room in ['General', 'Design studio', 'General']) {
      await tester.tap(find.text(room).first);
      for (var frame = 0; frame < 12; frame++) {
        await tester.pump(const Duration(milliseconds: 16));
        expect(find.textContaining('The start of'), findsNothing);
      }
    }
    await tester.pumpWidget(const SizedBox());
  });

  test('application and Glass runtime do not import Material or use Material icons', () {
    for (final root in [
      Directory('lib'),
      Directory('../../packages/glass/lib'),
    ]) {
      for (final file
          in root
              .listSync(recursive: true)
              .whereType<File>()
              .where((f) => f.path.endsWith('.dart'))) {
        final source = file.readAsStringSync();
        expect(
          source,
          isNot(contains('package:flutter/material.dart')),
          reason: file.path,
        );
        expect(
          RegExp(r'(?<!Cupertino)\bIcons\.').hasMatch(source),
          isFalse,
          reason: file.path,
        );
      }
    }
  });
}
