import 'package:bloat/app/appearance_panel.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/appearance.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  Future<AppearancePreferences? Function()> showPanel(
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(900, 1100);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    AppearancePreferences? saved;
    await tester.pumpWidget(
      BloatApplication(
        home: AppearancePanel(
          preferences: const AppearancePreferences(),
          onChanged: (value) => saved = value,
        ),
      ),
    );
    return () => saved;
  }

  Future<void> toggle(WidgetTester tester, MessageHoverAction action) async {
    final tile = find.byKey(ValueKey('hover-action-${action.name}'));
    await tester.ensureVisible(tile);
    await tester.tap(tile);
    await tester.pumpAndSettle();
  }

  testWidgets('each hover action has its own switch, off by default', (
    tester,
  ) async {
    final saved = await showPanel(tester);
    expect(find.text('Hover actions'), findsOneWidget);
    for (final action in MessageHoverAction.values) {
      final tile = find.byKey(ValueKey('hover-action-${action.name}'));
      expect(
        find.descendant(of: tile, matching: find.text(action.label)),
        findsOneWidget,
      );
      expect(
        find.descendant(of: tile, matching: find.byType(Icon)),
        findsOneWidget,
      );
    }

    await toggle(tester, MessageHoverAction.copy);
    expect(saved()!.hoverActions, {MessageHoverAction.copy});
    await toggle(tester, MessageHoverAction.reply);
    expect(saved()!.hoverActions, {
      MessageHoverAction.reply,
      MessageHoverAction.copy,
    });
    await toggle(tester, MessageHoverAction.copy);
    expect(saved()!.hoverActions, {MessageHoverAction.reply});
    expect(tester.takeException(), isNull);
  }, variant: TargetPlatformVariant.desktop());

  testWidgets('iOS has no hover actions to choose', (tester) async {
    await showPanel(tester);
    expect(find.text('Hover actions'), findsNothing);
    expect(find.byKey(const ValueKey('hover-action-reply')), findsNothing);
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));
}
