import 'package:bloat/app/bloat_app.dart';
import 'package:bloat/app/mobile_shell.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/preview_backend.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter/services.dart' show Clipboard;
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('react, select a passage in place, and copy it on iOS', (
    tester,
  ) async {
    // Pushing the context menu while a finger is down makes Navigator cancel
    // that pointer. Forward the engine's cancel to the original recognizer.
    final previous = binding.shouldPropagateDevicePointerEvents;
    binding.shouldPropagateDevicePointerEvents = true;
    addTearDown(() => binding.shouldPropagateDevicePointerEvents = previous);
    await tester.pumpWidget(BloatApp(initialBackend: ThreadedPreviewBackend()));
    await tester.pumpAndSettle();
    await tester.tap(find.text('General').hitTestable().first);
    await tester.pumpAndSettle();
    final controller = tester
        .widget<MobileShell>(find.byType(MobileShell))
        .controller;
    const text = 'Absolutely. Same place, around ten?';
    final message = controller.timeline.value.messages.lastWhere(
      (m) => m.body == text,
    );
    final body = find.byKey(ValueKey('message-body-${message.id}'));
    final menu = find.byKey(const ValueKey('message-action-menu'));
    Future<void> open() async {
      await tester.longPress(body.hitTestable());
      await tester.pumpAndSettle();
      expect(menu, findsOneWidget);
    }

    final heart = find.byKey(const ValueKey('quick-reaction-❤️'));
    final badge = find.byKey(ValueKey('reaction-${message.id}-❤️'));
    await open();
    await tester.tap(heart);
    await tester.pumpAndSettle();
    expect(badge, findsOneWidget);
    await open();
    await tester.tap(heart);
    await tester.pumpAndSettle();
    expect(badge, findsNothing);

    await open();
    await tester.tap(find.bySemanticsLabel('Choose emoji'));
    await tester.pumpAndSettle();
    final sheet = find.byKey(const ValueKey('emoji-sheet'));
    expect(sheet, findsOneWidget);
    final search = find.descendant(
      of: sheet,
      matching: find.byType(EditableText),
    );
    await tester.enterText(search, 'otter');
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('🦦')));
    await tester.pumpAndSettle();
    expect(find.byKey(ValueKey('reaction-${message.id}-🦦')), findsOneWidget);

    await open();
    await tester.tap(find.text('Select text'));
    await tester.pumpAndSettle();
    final region = find
        .ancestor(of: body, matching: find.byType(SelectableRegion))
        .first;
    final state = tester.state<SelectableRegionState>(region);
    final box = tester.renderObject<RenderBox>(region);
    final handle =
        box.localToGlobal(state.selectionEndpoints.last.point) +
        const Offset(0, 3);
    final paragraph = tester.renderObject<RenderParagraph>(
      find.descendant(of: body, matching: find.byType(RichText)).first,
    );
    final prefix = paragraph
        .getBoxesForSelection(
          const TextSelection(baseOffset: 0, extentOffset: 15),
        )
        .last
        .toRect();
    final target =
        paragraph.localToGlobal(prefix.bottomRight) + const Offset(0, 3);
    await tester.timedDragFrom(
      handle,
      target - handle,
      const Duration(milliseconds: 460),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Copy').hitTestable());
    await tester.pumpAndSettle();
    final copied = (await Clipboard.getData(Clipboard.kTextPlain))?.text ?? '';
    expect(copied, isNotEmpty);
    expect(text.startsWith(copied), isTrue);
    expect(copied.length, lessThan(text.length));
    expect(menu, findsNothing);

    final freshBody = tester.renderObject<RenderParagraph>(
      find.descendant(of: body, matching: find.byType(RichText)).first,
    );
    final word = freshBody
        .getBoxesForSelection(
          const TextSelection(baseOffset: 12, extentOffset: 16),
        )
        .single
        .toRect();
    final point = freshBody.localToGlobal(word.center);
    await tester.tapAt(point);
    await tester.pump(const Duration(milliseconds: 80));
    await tester.tapAt(point);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Copy').hitTestable());
    await tester.pumpAndSettle();
    expect((await Clipboard.getData(Clipboard.kTextPlain))?.text, 'Same');
  });
}
