import 'package:bloat/app/message_warning_icon.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/appearance.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/features/timeline/irc_message_row.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/glass_finders.dart';

ChatMessage message(String id, MessageAuthenticity authenticity) => ChatMessage(
  id: id,
  eventId: '\$$id',
  senderId: '@alice:test',
  senderName: 'Alice',
  body: 'A compact message',
  timestamp: DateTime(2026, 11, 8, 13, 10),
  authenticity: authenticity,
);

void main() {
  testWidgets('warning details appear on hover and remain accessible', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: const Offset(1, 1));
    try {
      for (final authenticity in MessageAuthenticity.values) {
        await tester.pumpWidget(
          BloatApplication(
            home: CupertinoPageScaffold(
              child: Center(
                child: SizedBox(
                  width: 700,
                  child: MessageRow(
                    message: message('message', authenticity),
                    usernameColumnWidth: 144,
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final warning = authenticity.warning;
        if (warning == null) {
          expect(find.byType(MessageWarningIcon), findsNothing);
          continue;
        }
        expect(find.byType(MessageWarningIcon), findsOneWidget);
        expect(findGlassTooltip(warning), findsOneWidget);
        expect(find.text(warning), findsNothing);
        expect(find.bySemanticsLabel(warning), findsOneWidget);
        await mouse.moveTo(tester.getCenter(find.byType(MessageWarningIcon)));
        await tester.pump(const Duration(milliseconds: 600));
        expect(find.text(warning), findsOneWidget);
        await mouse.moveTo(const Offset(1, 1));
        await tester.pumpAndSettle();
        expect(find.text(warning), findsNothing);
        expect(tester.takeException(), isNull);
      }
    } finally {
      await mouse.removePointer();
      semantics.dispose();
    }
  });

  testWidgets('authenticity warning keeps message height and body alignment', (
    tester,
  ) async {
    for (final fontSize in [11.0, 14.0]) {
      for (final width in [390.0, 700.0]) {
        await tester.pumpWidget(
          BloatApplication(
            theme: bloatTheme(
              Brightness.dark,
              preferences: AppearancePreferences(messageTextSize: fontSize),
            ),
            home: CupertinoPageScaffold(
              child: Align(
                alignment: Alignment.topLeft,
                child: SizedBox(
                  width: width,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      for (final authenticity in [
                        MessageAuthenticity.verified,
                        MessageAuthenticity.unverifiedIdentity,
                      ])
                        MessageRow(
                          key: ValueKey(authenticity),
                          message: message(authenticity.name, authenticity),
                          usernameColumnWidth: 90,
                        ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final verified = tester.getRect(
          find.byKey(const ValueKey(MessageAuthenticity.verified)),
        );
        final warning = tester.getRect(
          find.byKey(const ValueKey(MessageAuthenticity.unverifiedIdentity)),
        );
        expect(warning.size, verified.size);
        final verifiedBody = tester.getRect(
          find.byKey(const ValueKey('message-body-verified')),
        );
        final warningBody = tester.getRect(
          find.byKey(const ValueKey('message-body-unverifiedIdentity')),
        );
        expect(
          warningBody.shift(-warning.topLeft),
          verifiedBody.shift(-verified.topLeft),
        );
        Rect senderRect(MessageAuthenticity authenticity) => tester.getRect(
          find.descendant(
            of: find.byKey(ValueKey(authenticity)),
            matching: find.text('Alice'),
          ),
        );
        expect(
          senderRect(MessageAuthenticity.unverifiedIdentity).right,
          senderRect(MessageAuthenticity.verified).right,
        );
        expect(tester.takeException(), isNull);
      }
    }
  });

  testWidgets('quoted reply and current message retain their own warning', (
    tester,
  ) async {
    await tester.pumpWidget(
      BloatApplication(
        home: CupertinoPageScaffold(
          child: Center(
            child: SizedBox(
              width: 700,
              child: MessageRow(
                message:
                    message(
                      'reply',
                      MessageAuthenticity.unverifiedIdentity,
                    ).copyWith(
                      reply: const ReplyPreview(
                        eventId: r'$original',
                        senderId: '@bob:test',
                        senderName: 'Bob',
                        body: 'Original message',
                        unavailable: false,
                        authenticity: MessageAuthenticity.sentInClear,
                      ),
                    ),
                usernameColumnWidth: 144,
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(MessageWarningIcon), findsNWidgets(2));
    expect(
      findGlassTooltip('Sender identity has not been verified'),
      findsOneWidget,
    );
    final quote = find.byKey(const ValueKey('reply-preview-reply'));
    expect(
      find.descendant(
        of: quote,
        matching: findGlassTooltip(
          'Unencrypted message in an encrypted conversation',
        ),
      ),
      findsOneWidget,
    );
    expect(find.text('Original message'), findsOneWidget);
    expect(find.text('A compact message'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
