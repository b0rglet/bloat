import 'package:bloat/core/appearance.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/workspace.dart';
import 'package:bloat/features/composer/message_composer.dart';
import 'package:bloat/features/timeline/irc_message_row.dart';
import 'package:bloat/features/timeline/message_text.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:flutter/services.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

import 'chat_controller_test.dart' show firstRoom;
import 'message_actions_controller_test.dart' show actionMessage;
import 'workspace_controller_test.dart' show WorkspaceTestBackend;

class KeyBackend extends WorkspaceTestBackend {
  KeyBackend(super.initialWorkspace);
  final sent = <String>[];
  @override
  Future<void> sendText(String roomId, String body) async {
    sent.add(body);
  }
}

void main() {
  testWidgets(
    'modified Enter sends while ordinary Enter inserts a newline and IME stays active',
    (tester) async {
      // The Windows simulator uses VK_RETURN for both physical keys.
      Future<bool> keypadEnter() => tester.sendKeyEvent(
        defaultTargetPlatform == TargetPlatform.windows
            ? LogicalKeyboardKey.enter
            : LogicalKeyboardKey.numpadEnter,
        physicalKey: PhysicalKeyboardKey.numpadEnter,
      );

      const prefs = AppearancePreferences(sendKey: SendKey.modifiedEnter);
      final backend = KeyBackend(const WorkspaceSnapshot(appearance: prefs));
      final controller = ChatController(backend)..start();
      await tester.pumpWidget(
        BloatApplication(
          theme: bloatTheme(Brightness.dark, preferences: prefs),
          home: CupertinoPageScaffold(
            child: MessageComposer(controller: controller, room: firstRoom),
          ),
        ),
      );
      final input = find.byKey(const ValueKey('message-input'));
      await tester.enterText(input, 'Keep typing');
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await keypadEnter();
      await tester.pump();
      expect(backend.sent, isEmpty);
      // The platform text service commits the newline after the key is passed
      // through. Raw test key events do not emulate that native text input.
      tester.testTextInput.updateEditingValue(
        const TextEditingValue(
          text: 'Keep typing\n',
          selection: TextSelection.collapsed(offset: 12),
        ),
      );
      await tester.pump();
      expect(
        tester.widget<BloatTextField>(input).controller!.text,
        'Keep typing\n',
      );
      tester.testTextInput.updateEditingValue(
        const TextEditingValue(
          text: 'composing',
          composing: TextRange(start: 0, end: 9),
        ),
      );
      final primary = defaultTargetPlatform == TargetPlatform.macOS
          ? LogicalKeyboardKey.metaLeft
          : LogicalKeyboardKey.controlLeft;
      await tester.sendKeyDownEvent(primary);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await keypadEnter();
      await tester.sendKeyUpEvent(primary);
      await tester.pump();
      expect(backend.sent, isEmpty);
      await tester.enterText(input, 'Ready');
      // IMEs may finish by collapsing the composing range instead of clearing
      // it; this is committed text and must not leave sending disabled.
      tester.testTextInput.updateEditingValue(
        const TextEditingValue(
          text: 'Ready',
          selection: TextSelection.collapsed(offset: 5),
          composing: TextRange.collapsed(5),
        ),
      );
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();
      expect(backend.sent, ['Ready']);
      await tester.enterText(input, 'Keypad');
      await tester.sendKeyDownEvent(primary);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await keypadEnter();
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      expect(backend.sent, ['Ready']);
      await keypadEnter();
      await tester.sendKeyUpEvent(primary);
      await tester.pumpAndSettle();
      expect(backend.sent, ['Ready', 'Keypad']);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(controller.dispose);
    },
    variant: TargetPlatformVariant({
      TargetPlatform.macOS,
      TargetPlatform.windows,
      TargetPlatform.linux,
    }),
  );

  testWidgets('message size and density change actual row geometry', (
    tester,
  ) async {
    final message = actionMessage('geometry');
    Future<double> height(MessageDensity density) async {
      await tester.pumpWidget(
        BloatApplication(
          theme: bloatTheme(
            Brightness.dark,
            preferences: AppearancePreferences(
              messageTextSize: 18,
              density: density,
            ),
          ),
          home: CupertinoPageScaffold(
            child: Align(
              alignment: Alignment.topLeft,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  MessageRow(message: message, usernameColumnWidth: 144),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        tester.widget<MessageText>(find.byType(MessageText)).style.fontSize,
        18,
      );
      return tester.getSize(find.byType(MessageRow)).height;
    }

    final compact = await height(MessageDensity.compact);
    final comfortable = await height(MessageDensity.comfortable);
    expect(comfortable - compact, closeTo(6, .01));
  });
}
