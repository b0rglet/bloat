import 'package:bloat/app/bloat_app.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/app/glass_widgets.dart';
import 'package:bloat/core/preview_backend.dart';
import 'package:bloat/core/maintenance_backend.dart';
import 'package:bloat/features/rooms/room_switcher.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/glass_finders.dart';

class _KeyboardBackend extends PreviewBackend implements CachedSearchBackend {
  _KeyboardBackend({super.roomCount});
  @override
  Stream<CachedSearchSnapshot> searchCachedMessages(
    String query, {
    String? roomId,
    bool oldestFirst = false,
  }) => const Stream.empty();
}

final _platforms = TargetPlatformVariant({
  TargetPlatform.macOS,
  TargetPlatform.windows,
  TargetPlatform.linux,
});
LogicalKeyboardKey get _primary => defaultTargetPlatform == TargetPlatform.macOS
    ? LogicalKeyboardKey.metaLeft
    : LogicalKeyboardKey.controlLeft;

Future<void> _show(WidgetTester tester, {int roomCount = 8}) async {
  tester.view.physicalSize = const Size(1180, 780);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    BloatApp(initialBackend: _KeyboardBackend(roomCount: roomCount)),
  );
  await tester.pumpAndSettle();
  await tester.tap(find.text('General'));
  await tester.pumpAndSettle();
  final field = tester.widget<BloatTextField>(
    find.byKey(const ValueKey('message-input')),
  );
  expect(field.focusNode!.hasFocus, isTrue);
  tester.testTextInput.enterText('Keep this draft');
  await tester.pump();
  expect(field.controller!.text, 'Keep this draft');
}

void main() {
  testWidgets('settings shortcut works before selecting a room or text field', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1180, 780);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(BloatApp(initialBackend: _KeyboardBackend()));
    await tester.pumpAndSettle();
    await tester.sendKeyDownEvent(_primary);
    await tester.sendKeyEvent(LogicalKeyboardKey.comma);
    await tester.sendKeyUpEvent(_primary);
    await tester.pumpAndSettle();
    expect(find.text('Settings'), findsOneWidget);
    expect(tester.takeException(), isNull);
  }, variant: _platforms);
  for (final (key, title) in [
    (LogicalKeyboardKey.keyF, 'Search messages'),
    (LogicalKeyboardKey.comma, 'Settings'),
    (LogicalKeyboardKey.keyL, 'Open a Matrix link'),
  ]) {
    testWidgets('primary ${key.keyLabel} opens $title from the composer', (
      tester,
    ) async {
      await _show(tester);
      await tester.sendKeyDownEvent(_primary);
      await tester.sendKeyEvent(key);
      await tester.sendKeyUpEvent(_primary);
      await tester.pumpAndSettle();
      expect(find.text(title), findsOneWidget);
      expect(tester.takeException(), isNull);
    }, variant: _platforms);
  }
  testWidgets('room-switch shortcut ignores repeats and labels match the OS', (
    tester,
  ) async {
    await _show(tester);
    expect(
      findGlassTooltip(
        defaultTargetPlatform != TargetPlatform.macOS
            ? 'Quick switcher (Ctrl+K)'
            : 'Quick switcher (⌘K)',
      ),
      findsOneWidget,
    );
    await tester.sendKeyDownEvent(_primary);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.keyK);
    await tester.sendKeyRepeatEvent(LogicalKeyboardKey.keyK);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.keyK);
    await tester.sendKeyUpEvent(_primary);
    await tester.pumpAndSettle();
    expect(find.byType(BloatDialog, skipOffstage: false), findsOneWidget);
    expect(
      find.byWidgetPredicate(
        (widget) =>
            widget is BloatTextField &&
            widget.placeholder == 'Go to a conversation…',
      ),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  }, variant: _platforms);
  testWidgets(
    'room switcher keeps the highlighted match visible and opens it with Return',
    (tester) async {
      await _show(tester, roomCount: 50);
      await tester.sendKeyDownEvent(_primary);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyK);
      await tester.sendKeyUpEvent(_primary);
      await tester.pumpAndSettle();
      final switcher = find.byType(RoomSwitcher);
      final input = find.descendant(
        of: switcher,
        matching: find.byType(EditableText),
      );
      await tester.enterText(input, '@you:local.preview');
      await tester.pump();
      expect(find.text('No matching conversations'), findsOneWidget);
      await tester.enterText(input, 'local.preview');
      await tester.pump();
      expect(find.text('No matching conversations'), findsOneWidget);
      for (final query in ['view-25', '!preview-25:local.preview']) {
        await tester.enterText(input, query);
        await tester.pump();
        expect(
          find.descendant(of: switcher, matching: find.text('Conversation 26')),
          findsOneWidget,
        );
      }
      await tester.enterText(input, 'no such room');
      await tester.pump();
      expect(find.text('No matching conversations'), findsOneWidget);
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      expect(tester.widget<EditableText>(input).focusNode.hasFocus, isTrue);
      await tester.enterText(input, '  Conversation  ');
      await tester.pumpAndSettle();
      for (int i = 0; i < 18; i++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      }
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.pumpAndSettle();
      final target = find.descendant(
        of: switcher,
        matching: find.text('Conversation 26'),
      );
      expect(target.hitTestable(), findsOneWidget);
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      expect(switcher, findsNothing);
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('conversation-toolbar')),
          matching: find.text('Conversation 26'),
        ),
        findsOneWidget,
      );
      final composer = find.byKey(const ValueKey('message-input'));
      BloatTextField field() => tester.widget<BloatTextField>(composer);
      expect(field().focusNode!.hasFocus, isTrue);
      expect(field().controller!.text, isEmpty);
      await tester.sendKeyDownEvent(_primary);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyK);
      await tester.sendKeyUpEvent(_primary);
      await tester.pumpAndSettle();
      await tester.enterText(input, 'General');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      expect(field().focusNode!.hasFocus, isTrue);
      expect(field().controller!.text, 'Keep this draft');
      expect(
        field().controller!.selection,
        TextSelection.collapsed(offset: 'Keep this draft'.length),
      );
      expect(tester.testTextInput.hasAnyClients, isTrue);
      tester.testTextInput.enterText('Keep this draft going');
      await tester.pump();
      expect(field().controller!.text, 'Keep this draft going');
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    },
    variant: _platforms,
  );

  testWidgets(
    'dismissing the switcher preserves an active draft and selection',
    (tester) async {
      await _show(tester);
      final input = find.byKey(const ValueKey('message-input'));
      final composer = tester.widget<BloatTextField>(input);
      const selection = TextSelection(baseOffset: 5, extentOffset: 9);
      composer.controller!.selection = selection;
      await tester.sendKeyDownEvent(_primary);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyK);
      await tester.sendKeyUpEvent(_primary);
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.byType(RoomSwitcher), findsNothing);
      expect(composer.focusNode!.hasFocus, isTrue);
      expect(composer.controller!.text, 'Keep this draft');
      expect(composer.controller!.selection, selection);
    },
    variant: _platforms,
  );

  testWidgets('Windows AltGr and Windows-key chords do not open app commands', (
    tester,
  ) async {
    await _show(tester);
    for (final modifiers in [
      [LogicalKeyboardKey.controlLeft, LogicalKeyboardKey.altRight],
      [LogicalKeyboardKey.metaLeft],
    ]) {
      for (final key in modifiers) {
        await tester.sendKeyDownEvent(key);
      }
      await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
      await tester.sendKeyEvent(LogicalKeyboardKey.comma);
      for (final key in modifiers.reversed) {
        await tester.sendKeyUpEvent(key);
      }
      await tester.pumpAndSettle();
      expect(find.byType(BloatDialog), findsNothing);
      expect(find.text('Search messages'), findsNothing);
      expect(
        tester
            .widget<BloatTextField>(find.byKey(const ValueKey('message-input')))
            .controller!
            .text,
        'Keep this draft',
      );
    }
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));
}
