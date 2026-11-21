import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glass/glass.dart';

const _message = 'Moving help';
const _targetKey = ValueKey('help-target');
const _tooltip = GlassTooltip(
  message: _message,
  child: SizedBox(key: _targetKey, width: 100, height: 100),
);

Widget _host(Widget child) => CupertinoApp(
  home: GlassTheme(data: const GlassThemeData(), child: child),
);

Future<TestGesture> _hover(WidgetTester tester, Offset position) async {
  final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
  await mouse.addPointer(location: const Offset(1, 1));
  await mouse.moveTo(position);
  await tester.pump(const Duration(milliseconds: 500));
  await tester.pump();
  return mouse;
}

Rect _tagRect(WidgetTester tester, [String message = _message]) {
  final text = find.text(message);
  expect(text, findsOneWidget);
  final box = find
      .ancestor(of: text, matching: find.byType(DecoratedBox))
      .first;
  expect(
    (tester.widget<DecoratedBox>(box).decoration as BoxDecoration).color,
    const GlassThemeData().palette.material,
  );
  final tag = tester.getRect(box), paragraph = tester.getRect(text);
  expect(paragraph.left - tag.left, closeTo(8, .01));
  expect(tag.right - paragraph.right, closeTo(8, .01));
  expect(paragraph.top - tag.top, closeTo(5, .01));
  expect(tag.bottom - paragraph.bottom, closeTo(5, .01));
  return tag;
}

void main() {
  testWidgets('shown tag follows the same subtree when its ancestor moves', (
    tester,
  ) async {
    final position = ValueNotifier(const Offset(100, 100));
    addTearDown(position.dispose);
    await tester.pumpWidget(
      _host(
        ValueListenableBuilder(
          valueListenable: position,
          child: _tooltip,
          builder: (_, offset, child) => Stack(
            children: [
              Positioned(left: offset.dx, top: offset.dy, child: child!),
            ],
          ),
        ),
      ),
    );
    const pointer = Offset(150, 150);
    final mouse = await _hover(tester, pointer);
    final state = tester.state(find.byType(GlassTooltip));
    final beforeTarget = tester.getRect(find.byKey(_targetKey));
    final beforeTag = _tagRect(tester);
    expect(beforeTag.top, beforeTarget.bottom + 6);

    position.value += const Offset(20, 10);
    await tester.pump();
    await tester.pump();
    final afterTarget = tester.getRect(find.byKey(_targetKey));
    expect(afterTarget, beforeTarget.shift(const Offset(20, 10)));
    expect(
      beforeTarget.contains(pointer) && afterTarget.contains(pointer),
      isTrue,
    );
    expect(tester.state(find.byType(GlassTooltip)), same(state));
    expect(_tagRect(tester), beforeTag.shift(const Offset(20, 10)));
    expect(tester.binding.hasScheduledFrame, isFalse);
    await mouse.removePointer();
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('shown tag follows scroll while the pointer stays inside', (
    tester,
  ) async {
    final scroll = ScrollController();
    addTearDown(scroll.dispose);
    await tester.pumpWidget(
      _host(
        SingleChildScrollView(
          controller: scroll,
          child: const Padding(
            padding: EdgeInsets.only(left: 100, top: 100),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [_tooltip, SizedBox(height: 1000)],
            ),
          ),
        ),
      ),
    );
    const pointer = Offset(150, 150);
    final mouse = await _hover(tester, pointer);
    final state = tester.state(find.byType(GlassTooltip));
    final beforeTarget = tester.getRect(find.byKey(_targetKey));
    final beforeTag = _tagRect(tester);
    scroll.jumpTo(20);
    await tester.pump();
    await tester.pump();
    final afterTarget = tester.getRect(find.byKey(_targetKey));
    expect(afterTarget, beforeTarget.shift(const Offset(0, -20)));
    expect(
      beforeTarget.contains(pointer) && afterTarget.contains(pointer),
      isTrue,
    );
    expect(tester.state(find.byType(GlassTooltip)), same(state));
    expect(_tagRect(tester), beforeTag.shift(const Offset(0, -20)));
    expect(tester.binding.hasScheduledFrame, isFalse);
    await mouse.removePointer();
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('shown tag stays within a resized viewport', (tester) async {
    tester.view.physicalSize = const Size(800, 600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    const message =
        'A long help tag that needs room near the edge of the window';
    await tester.pumpWidget(
      _host(
        const Stack(
          children: [
            Positioned(
              left: 580,
              top: 400,
              child: GlassTooltip(
                message: message,
                child: SizedBox(key: _targetKey, width: 140, height: 100),
              ),
            ),
          ],
        ),
      ),
    );
    final mouse = await _hover(tester, const Offset(650, 450));
    final target = tester.getRect(find.byKey(_targetKey));
    final before = _tagRect(tester, message);
    expect(before.top, target.bottom + 6);
    expect(before.right, lessThanOrEqualTo(792));
    expect(before.bottom, lessThanOrEqualTo(592));

    tester.view.physicalSize = const Size(720, 520);
    await tester.pump();
    await tester.pump();
    expect(tester.getRect(find.byKey(_targetKey)), target);
    final after = _tagRect(tester, message);
    expect(after.bottom, closeTo(target.top - 6, .01));
    expect(after.right, closeTo(712, .01));
    expect(after.left, greaterThanOrEqualTo(8));
    expect(after.top, greaterThanOrEqualTo(8));
    expect(tester.binding.hasScheduledFrame, isFalse);
    await mouse.removePointer();
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final excluded in [false, true]) {
    testWidgets('tooltip semantics remain available (excluded=$excluded)', (
      tester,
    ) async {
      final semantics = tester.ensureSemantics();
      try {
        await tester.pumpWidget(
          _host(
            Center(
              child: GlassTooltip(
                message: _message,
                excludeFromSemantics: excluded,
                child: const SizedBox(width: 100, height: 100),
              ),
            ),
          ),
        );
        expect(
          tester
              .getSemantics(find.byType(GlassTooltip))
              .getSemanticsData()
              .tooltip,
          excluded ? '' : _message,
        );
        final mouse = await _hover(
          tester,
          tester.getCenter(find.byType(GlassTooltip)),
        );
        _tagRect(tester);
        expect(
          tester
              .getSemantics(find.byType(GlassTooltip))
              .getSemanticsData()
              .tooltip,
          excluded ? '' : _message,
        );
        await mouse.removePointer();
        await tester.pumpWidget(const SizedBox.shrink());
      } finally {
        semantics.dispose();
      }
    });
  }

  testWidgets('hover delay, pointer exit and pointer down still hide the tag', (
    tester,
  ) async {
    await tester.pumpWidget(
      _host(
        const Center(
          child: GlassTooltip(
            message: _message,
            child: ColoredBox(
              color: Color(0xff202020),
              child: SizedBox(key: _targetKey, width: 100, height: 100),
            ),
          ),
        ),
      ),
    );
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: const Offset(1, 1));
    final target = tester.getCenter(find.byKey(_targetKey));
    await mouse.moveTo(target);
    await tester.pump(const Duration(milliseconds: 499));
    expect(find.text(_message), findsNothing);
    await tester.pump(const Duration(milliseconds: 1));
    await tester.pump();
    _tagRect(tester);
    await mouse.down(target);
    await tester.pump();
    expect(find.text(_message), findsNothing);
    await mouse.up();

    await mouse.moveTo(const Offset(1, 1));
    await mouse.moveTo(target);
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump();
    _tagRect(tester);
    await mouse.moveTo(const Offset(1, 1));
    await tester.pump();
    expect(find.text(_message), findsNothing);
    await mouse.removePointer();
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('unmount removes a shown tag and cancels a pending hover', (
    tester,
  ) async {
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: const Offset(1, 1));
    for (final shown in [false, true]) {
      await tester.pumpWidget(_host(const Center(child: _tooltip)));
      await mouse.moveTo(tester.getCenter(find.byKey(_targetKey)));
      if (shown) {
        await tester.pump(const Duration(milliseconds: 500));
        await tester.pump();
        _tagRect(tester);
      }
      await tester.pumpWidget(const SizedBox.shrink());
      await mouse.moveTo(const Offset(1, 1));
      await tester.pump(const Duration(seconds: 1));
      expect(find.text(_message), findsNothing);
      expect(tester.takeException(), isNull);
      expect(tester.binding.hasScheduledFrame, isFalse);
    }
    await mouse.removePointer();
  });
}
