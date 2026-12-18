import 'package:bloat/app/bloat_app.dart';
import 'package:bloat/core/preview_backend.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  Future<void> open(
    WidgetTester tester, {
    Size size = const Size(1180, 780),
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(BloatApp(initialBackend: PreviewBackend()));
    await tester.pumpAndSettle();
    await tester.tap(find.text('General'));
    await tester.pumpAndSettle();
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    });
  }

  testWidgets(
    'Spaces rail and compact conversation list reach the window edges',
    (tester) async {
      await open(tester);
      final sidebar = find.byKey(const ValueKey('sidebar-glass'));
      final rail = find.byKey(const ValueKey('spaces-rail'));
      expect(tester.getTopLeft(rail), Offset.zero);
      expect(tester.getSize(rail).height, 780);
      expect(tester.getTopLeft(sidebar), Offset(tester.getRect(rail).right, 0));
      expect(tester.getSize(sidebar).height, 780);
      final header = tester.getRect(
        find.byKey(const ValueKey('room-sidebar-header')),
      );
      final search = tester.getRect(
        find.byKey(const ValueKey('conversation-search')),
      );
      expect(search.top - header.bottom, greaterThanOrEqualTo(8));
      final first = tester.getTopLeft(find.text('Design studio')).dy;
      final second = tester.getTopLeft(find.text('Weekend plans')).dy;
      expect(second - first, inInclusiveRange(30, 38));
    },
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );
  testWidgets(
    'toolbar and composer leave space for the conversation at minimum window size',
    (tester) async {
      await open(tester, size: const Size(760, 560));
      expect(
        tester
            .getSize(find.byKey(const ValueKey('conversation-toolbar')))
            .height,
        44,
      );
      expect(
        tester.getSize(find.byKey(const ValueKey('composer-glass'))).height,
        lessThanOrEqualTo(46),
      );
      expect(find.textContaining('Enter to send ·'), findsNothing);
      await tester.enterText(
        find.byKey(const ValueKey('message-input')),
        'A draft',
      );
      await tester.tap(find.text('Design studio'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('General').first);
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<BloatTextField>(find.byKey(const ValueKey('message-input')))
            .controller!
            .text,
        'A draft',
      );
      expect(tester.takeException(), isNull);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );
  testWidgets(
    'a wide sidebar and large draft survive shrinking to the desktop minimum',
    (tester) async {
      await open(tester, size: const Size(1440, 900));
      await tester.drag(
        find.byKey(const ValueKey('sidebar-resize')),
        const Offset(140, 0),
      );
      await tester.pumpAndSettle();
      final sidebar = find.byKey(const ValueKey('sidebar-glass'));
      expect(tester.getSize(sidebar).width, 380);
      final input = find.byKey(const ValueKey('message-input'));
      final draft = List.filled(12, 'Line of a longer draft').join('\n');
      await tester.enterText(input, draft);
      tester.platformDispatcher.textScaleFactorTestValue = 2;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      for (final size in [const Size(760, 560), const Size(1440, 900)]) {
        tester.view.physicalSize = size;
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(tester.getSize(sidebar).width, 380);
        expect(tester.widget<BloatTextField>(input).controller!.text, draft);
        expect(input.hitTestable(), findsOneWidget);
        expect(
          find.byKey(const ValueKey('send-message')).hitTestable(),
          findsOneWidget,
        );
        expect(
          tester
              .getSize(find.byKey(const ValueKey('timeline-viewport')))
              .height,
          greaterThan(80),
        );
      }
    },
    variant: TargetPlatformVariant({
      TargetPlatform.macOS,
      TargetPlatform.windows,
      TargetPlatform.linux,
    }),
  );
}
