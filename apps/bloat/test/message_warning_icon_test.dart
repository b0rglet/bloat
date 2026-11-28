import 'package:bloat/app/message_warning_icon.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/appearance.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/features/timeline/irc_message_row.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/glass_finders.dart';
import 'support/generic_platform.dart';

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
  useGenericPlatform();
  genericTestWidgets(
    'warning is a keyboard action with message-specific security details',
    (tester) async {
      final semantics = tester.ensureSemantics();
      try {
        await tester.pumpWidget(
          BloatApplication(
            home: CupertinoPageScaffold(
              child: MessageRow(
                message: message('clear', MessageAuthenticity.sentInClear),
                usernameColumnWidth: 144,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final warning = find.bySemanticsLabel(
          MessageAuthenticity.sentInClear.warning!,
        );
        expect(
          tester.getSemantics(warning),
          matchesSemantics(
            label: MessageAuthenticity.sentInClear.warning!,
            isButton: true,
            hasTapAction: true,
          ),
        );
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.space);
        await tester.pumpAndSettle();
        expect(find.text('Message security'), findsOneWidget);
        expect(find.text('Sender: @alice:test'), findsOneWidget);
        expect(
          find.textContaining('will not encrypt the message'),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);
      } finally {
        semantics.dispose();
      }
    },
  );
  genericTestWidgets('warning details appear on hover and remain accessible', (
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
        if (const {
          MessageAuthenticity.unknown,
          MessageAuthenticity.verified,
          MessageAuthenticity.unverifiedIdentity,
        }.contains(authenticity)) {
          expect(authenticity.warning, isNull);
          expect(find.byType(MessageWarningIcon), findsNothing);
          continue;
        }
        final warning = authenticity.warning!;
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

  genericTestWidgets('keyboard activation clears the hovered warning tooltip', (
    tester,
  ) async {
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: const Offset(1, 1));
    try {
      await tester.pumpWidget(
        BloatApplication(
          home: CupertinoPageScaffold(
            child: Center(
              child: MessageRow(
                message: message(
                  'hover-keyboard',
                  MessageAuthenticity.sentInClear,
                ),
                usernameColumnWidth: 144,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      await mouse.moveTo(tester.getCenter(find.byType(MessageWarningIcon)));
      await tester.pump(const Duration(milliseconds: 600));
      final warning = MessageAuthenticity.sentInClear.warning!;
      expect(find.text(warning), findsOneWidget);

      // Keep the pointer stationary: opening the route via keyboard must not
      // depend on another pointer-down event to remove the old hover overlay.
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pumpAndSettle();
      expect(find.text('Message security'), findsOneWidget);
      expect(find.text(warning), findsOneWidget);
      expect(find.text('Sender: @alice:test'), findsOneWidget);
      expect(tester.takeException(), isNull);

      await tester.tap(find.text('Done'));
      await tester.pumpAndSettle();
      await mouse.moveTo(const Offset(1, 1));
      await tester.pumpAndSettle();
      expect(find.text(warning), findsNothing);
    } finally {
      await mouse.removePointer();
    }
  });

  genericTestWidgets(
    'authenticity warning keeps message height and body alignment',
    (tester) async {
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
                          MessageAuthenticity.verificationViolation,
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
            find.byKey(
              const ValueKey(MessageAuthenticity.verificationViolation),
            ),
          );
          expect(warning.size, verified.size);
          final verifiedBody = tester.getRect(
            find.byKey(const ValueKey('message-body-verified')),
          );
          final warningBody = tester.getRect(
            find.byKey(const ValueKey('message-body-verificationViolation')),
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
            senderRect(MessageAuthenticity.verificationViolation).right,
            senderRect(MessageAuthenticity.verified).right,
          );
          expect(tester.takeException(), isNull);
        }
      }
    },
  );

  genericTestWidgets(
    'quoted reply and current message retain their own warning',
    (tester) async {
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
                        MessageAuthenticity.verificationViolation,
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
        findGlassTooltip('Previously verified sender identity has changed'),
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
    },
  );
}
