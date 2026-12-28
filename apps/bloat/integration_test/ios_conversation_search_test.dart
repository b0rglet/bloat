import 'package:bloat/app/bloat_app.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/app/mobile_shell.dart';
import 'package:bloat/core/preview_backend.dart';
import 'package:bloat/features/search/cached_search_dialog.dart';
import 'package:bloat/features/timeline/measured_timeline_row.dart';
import 'package:bloat/features/timeline/windowed_timeline.dart';
import 'package:fold_layout/fold_layout.dart';
import 'package:desktop_services/desktop_services.dart' as os;
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'UIKit supplies the current transparency preference to the glass theme',
    (tester) async {
      const services = os.DesktopServices();
      final first = services.events
          .where((event) => event is os.DesktopDisplayPreferencesChanged)
          .cast<os.DesktopDisplayPreferencesChanged>()
          .first;
      final settings = await services.displayPreferences.read();
      expect(
        (await first.timeout(const Duration(seconds: 5)))
            .preferences
            .reduceTransparency,
        settings.reduceTransparency,
      );
    },
  );

  testWidgets('room title and Back follow the visible conversation pane', (
    tester,
  ) async {
    await tester.pumpWidget(BloatApp(initialBackend: ThreadedPreviewBackend()));
    await tester.pumpAndSettle();
    await tester.tap(find.text('General').hitTestable().first);
    await tester.pumpAndSettle();
    final title = find.byKey(const ValueKey('mobile-room-title'));
    final viewport = find.byKey(const ValueKey('timeline-viewport'));
    expect(
      tester.getCenter(title).dx,
      closeTo(tester.getCenter(viewport).dx, 1),
    );
    final duo = FoldLayoutScope.of(tester.element(title));
    final media = MediaQueryData.fromView(tester.view);
    final singlePane = find
        .byType(CupertinoSearchTextField)
        .hitTestable()
        .evaluate()
        .isEmpty;
    if (duo.hingeStatus == FoldHingeStatus.fullyOpen &&
        media.orientation == Orientation.portrait &&
        singlePane) {
      final back = find
          .byKey(const ValueKey('mobile-tab-Back to chats'))
          .hitTestable();
      expect(
        back,
        findsOneWidget,
        reason:
            'native edge ${duo.barEdge}, view ${media.size}, safe area ${media.viewPadding}, obstacles ${duo.occlusions}',
      );
      expect(
        tester.getRect(back).left,
        greaterThanOrEqualTo(tester.getRect(viewport).right),
      );
      await tester.tap(back);
      await tester.pumpAndSettle();
      expect(
        find.byType(CupertinoSearchTextField).hitTestable(),
        findsOneWidget,
      );
      expect(title, findsNothing);
    }
  });

  testWidgets('Space switching and scoped search in the offline tour', (
    tester,
  ) async {
    await tester.pumpWidget(BloatApp(initialBackend: ThreadedPreviewBackend()));
    await tester.pumpAndSettle();

    final spaces = find.byKey(const ValueKey('mobile-spaces'));
    Future<void> selectSpace(String name) async {
      if (spaces.evaluate().isNotEmpty) {
        await tester.tap(spaces);
        await tester.pumpAndSettle();
      }
      final item = find.widgetWithText(CupertinoMenuItem, name);
      await tester.tap(
        item.evaluate().isNotEmpty ? item : find.bySemanticsLabel(name),
      );
      await tester.pumpAndSettle();
    }

    await selectSpace('Creative studio');
    expect(find.text('Photography'), findsOneWidget);
    expect(find.text('General').hitTestable(), findsNothing);
    await selectSpace('All conversations');
    await tester.tap(find.text('General').hitTestable().first);
    await tester.pumpAndSettle();

    final field = find.byKey(const ValueKey('composer-glass'));
    final plus = find.byKey(const ValueKey('mobile-attach'));
    final viewport = find.byKey(const ValueKey('timeline-viewport'));
    final heading = find.byKey(const ValueKey('mobile-room-title'));
    final scroll = tester
        .widget<WindowedTimeline>(find.byType(WindowedTimeline))
        .controller;
    expect(tester.getTopRight(plus).dx, lessThan(tester.getTopLeft(field).dx));
    expect(
      tester.getBottomLeft(viewport).dy,
      greaterThanOrEqualTo(tester.getBottomLeft(field).dy),
    );
    final media = MediaQueryData.fromView(tester.view);
    if (media.viewInsets.bottom == 0 &&
        media.viewPadding.right > 0 &&
        spaces.evaluate().isEmpty) {
      // The closed Duo's home indicator can overlay chat content.
      expect(tester.getBottomLeft(viewport).dy, closeTo(media.size.height, 1));
      expect(
        media.size.height - tester.getBottomLeft(field).dy,
        closeTo(media.viewPadding.bottom, 1),
      );
    }
    scroll.jumpTo(scroll.position.minScrollExtent);
    await tester.pumpAndSettle();
    final rows = find.byType(MeasuredTimelineRow);
    List<Rect> rowBounds() => [
      for (final row in tester.renderObjectList<RenderTimelineRow>(rows))
        row.localToGlobal(Offset.zero) & row.size,
    ];
    final inputBounds = tester.getRect(field);
    expect(rowBounds().every((row) => row.bottom <= inputBounds.top), isTrue);
    final start = tester.getCenter(viewport);
    await tester.timedDragFrom(
      start,
      const Offset(0, 160),
      const Duration(milliseconds: 480),
    );
    await tester.pumpAndSettle();
    expect(scroll.offset, greaterThan(16));
    expect(heading.hitTestable(), findsNothing);
    expect(plus.hitTestable(), findsOneWidget);
    expect(rowBounds().any(inputBounds.overlaps), isTrue);
    await tester.timedDragFrom(
      start,
      const Offset(0, -100),
      const Duration(milliseconds: 360),
    );
    await tester.pumpAndSettle();
    expect(heading.hitTestable(), findsOneWidget);

    final search = find.byType(CachedSearchDialog);
    final query = find.byKey(const ValueKey('cached-search-query'));
    Finder result(String body) =>
        find.descendant(of: search, matching: find.text(body));
    Future<void> enter(String value) async {
      await tester.enterText(query, value);
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pumpAndSettle();
    }

    Future<void> openSearch(String label) async {
      await tester.tap(find.bySemanticsLabel(label));
      await tester.pumpAndSettle();
    }

    const reply = 'Ten works for me. I’ll bring my camera.';
    const original = 'Saturday photo walk — where should we meet?';
    await openSearch('Search room');
    await enter('camera');
    expect(result(reply), findsOneWidget);
    await tester.tap(result(reply));
    await tester.pumpAndSettle();
    final thread = find.byKey(const ValueKey('thread-original'));
    for (
      var attempt = 0;
      attempt < 30 && thread.evaluate().isEmpty;
      attempt++
    ) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    final controller = tester
        .widget<MobileShell>(find.byType(MobileShell))
        .controller;
    expect(search, findsNothing);
    expect(
      thread,
      findsOneWidget,
      reason:
          'room ${controller.selection.value?.id}, hit ${controller.selectedSearchResult.value}, thread ${controller.threadTargetRoot.value}, warning ${controller.threadWarning.value}, pane ${controller.threadPanel.value?.timeline.value.error}',
    );

    expect(find.text('Search result').hitTestable(), findsOneWidget);

    await openSearch('Search thread');
    await enter('coffee');
    expect(find.text('0 matches'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('search-order')));
    await tester.pumpAndSettle();
    expect(find.text('Oldest first'), findsOneWidget);
    await enter('park');
    expect(result('Meet at the west entrance to the park?'), findsOneWidget);
    await enter('photo walk');
    await tester.tap(result(original));
    await tester.pumpAndSettle();
    expect(search, findsNothing);
    expect(
      find.byKey(const ValueKey('thread-original')).hitTestable(),
      findsOneWidget,
    );

    await openSearch('Search thread');
    await tester.tap(find.bySemanticsLabel('Close search'));
    await tester.pumpAndSettle();
    expect(search, findsNothing);
    expect(find.bySemanticsLabel('Search thread'), findsOneWidget);
  });
}
