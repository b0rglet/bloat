import 'package:bloat/app/mobile_layout.dart';
import 'package:bloat/app/mobile_sheet.dart';
import 'package:bloat/app/glass_widgets.dart';
import 'package:bloat/app/mobile_shell.dart';
import 'package:bloat/app/mobile_side_navigation.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/account_navigation.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/preview_backend.dart';
import 'package:flutter/foundation.dart'
    show debugDefaultTargetPlatformOverride;
import 'package:flutter_test/flutter_test.dart';
import 'package:fold_layout/fold_layout.dart';
import 'package:glass/glass.dart' show GlassSurface;

void main() {
  const phone = Size(390, 844);
  const tablet = Size(1024, 768);
  const dual = Size(900, 650);
  FoldLayout layout(
    List<Rect> divisions, {
    FoldBarEdge barEdge = FoldBarEdge.right,
    List<Rect> cameras = const [],
  }) => FoldLayout(
    viewSize: dual,
    supportsReservedRegions: true,
    divisions: divisions,
    occlusions: cameras,
    barEdge: barEdge,
  );
  test('phone keyboard and home indicator reserve their space once', () {
    const media = MediaQueryData(
      viewPadding: EdgeInsets.fromLTRB(0, 54, 0, 34),
    );
    final rooms = MobileLayout.resolve(phone, media, FoldLayout.empty);
    expect(rooms.primary, const Rect.fromLTRB(0, 54, 390, 758));
    expect(rooms.detail, isNull);
    expect(rooms.bar, const Rect.fromLTRB(0, 758, 390, 810));
    final chat = MobileLayout.resolve(
      phone,
      media.copyWith(viewInsets: const EdgeInsets.only(bottom: 310)),
      FoldLayout.empty,
      detailOpen: true,
    );
    expect(chat.primary, const Rect.fromLTRB(0, 54, 390, 534));
    expect(chat.bar, isNull);
  });
  test('iPad multitasking switches with available window width', () {
    final wide = MobileLayout.resolve(
      tablet,
      const MediaQueryData(),
      FoldLayout.empty,
    );
    expect(wide.primary.right, wide.detail!.left);
    final narrow = MobileLayout.resolve(
      const Size(430, 768),
      const MediaQueryData(),
      FoldLayout.empty,
    );
    expect(narrow.detail, isNull);
  });
  test(
    'compact room keeps a side bar only when its strip is already reserved',
    () {
      const outer = Size(470, 669);
      const media = MediaQueryData(
        viewPadding: EdgeInsets.only(right: 84, bottom: 34),
      );
      final geometry = FoldLayout(
        viewSize: outer,
        supportsReservedRegions: true,
        barEdge: FoldBarEdge.right,
        occlusions: const [Rect.fromLTWH(386, 0, 84, 140)],
      );
      final room = MobileLayout.resolve(
        outer,
        media,
        geometry,
        detailOpen: true,
      );
      expect(room.detail, isNull);
      expect(room.primary.right, 386);
      expect(room.bar, const Rect.fromLTRB(386, 140, 470, 635));
      expect(room.fitsSideAction, isTrue);
      expect(
        MobileLayout.resolve(
          outer,
          const MediaQueryData(),
          geometry,
          detailOpen: true,
        ).bar,
        isNull,
      );
      expect(
        MobileLayout.resolve(
          phone,
          const MediaQueryData(),
          FoldLayout.empty,
          detailOpen: true,
        ).bar,
        isNull,
      );
    },
  );
  test('Duo keeps nav, rooms and composer outside fold and inner camera', () {
    const hinge = Rect.fromLTRB(424, 0, 462, 650);
    const camera = Rect.fromLTRB(845, 0, 900, 90);
    for (final edge in [
      FoldBarEdge.left,
      FoldBarEdge.right,
      FoldBarEdge.bottom,
    ]) {
      final result = MobileLayout.resolve(
        dual,
        const MediaQueryData(),
        layout([hinge], barEdge: edge, cameras: [camera]),
      );
      for (final r in [result.primary, result.detail!, result.bar!]) {
        expect(r.overlaps(hinge), isFalse);
        expect(r.overlaps(camera), isFalse);
      }
    }
    const horizontal = Rect.fromLTRB(0, 312, 900, 338);
    final tabletop = MobileLayout.resolve(
      dual,
      const MediaQueryData(),
      layout([horizontal]),
    );
    expect(tabletop.primary.bottom, 312);
    expect(tabletop.detail!.top, 338);
    final login = MobileLayout.resolve(
      dual,
      const MediaQueryData(),
      layout([horizontal]),
      navigation: false,
    );
    expect(login.primary.overlaps(horizontal), isFalse);
    expect(login.bar, isNull);
  });
  testWidgets(
    'open Duo can switch chats and tap either edge of the side tabs',
    (tester) async {
      const size = Size(951, 669);
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = size;
      tester.view.viewPadding = const FakeViewPadding(right: 84, bottom: 34);
      addTearDown(tester.view.reset);
      final controller = ChatController(PreviewBackend())..start();
      addTearDown(controller.dispose);
      final nav = AccountNavigation()
        ..updateAccounts([
          AccountView(
            id: 'demo',
            userId: controller.backend.userId,
            controller: controller,
          ),
        ]);
      addTearDown(nav.dispose);
      final geometry = ValueNotifier(
        FoldLayout(
          viewSize: size,
          supportsReservedRegions: true,
          barEdge: FoldBarEdge.right,
          occlusions: const [Rect.fromLTWH(867, 0, 84, 124)],
        ),
      );
      addTearDown(geometry.dispose);
      await tester.pumpWidget(
        BloatApplication(
          home: FoldLayoutScope(
            source: geometry,
            child: MobileShell(
              onSettings: (_, _, [_]) {},
              controller: controller,
              navigation: nav,
              onAddAccount: () {},
              onLogout: () async {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final studio = nav.allRooms.firstWhere(
        (r) => r.room.name == 'Design studio',
      );
      final row = find.byKey(ValueKey(studio.ref));
      await tester.tapAt(tester.getRect(row).centerRight - const Offset(4, 0));
      await tester.pumpAndSettle();
      expect(controller.selection.value?.id, studio.room.id);
      expect(tester.widget<Semantics>(row).properties.selected, isTrue);
      final title = find.byKey(const ValueKey('mobile-room-title'));
      final timeline = find.byKey(const ValueKey('timeline-viewport'));
      expect(tester.getCenter(title).dx, tester.getCenter(timeline).dx);

      expect(find.byKey(const ValueKey('mobile-tab-Threads')), findsNothing);
      await tester.tap(title);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('copy-room-id')), findsOneWidget);
      expect(find.byKey(const ValueKey('room-info-threads')), findsNothing);
      await tester.tap(find.byKey(const ValueKey('mobile-tab-Back to room')));
      await tester.pumpAndSettle();
      expect(controller.threadSidebarOpen.value, isFalse);
      expect(controller.selection.value?.id, studio.room.id);

      Rect tab(String label) =>
          tester.getRect(find.byKey(ValueKey('mobile-tab-$label')));
      final account = tab('Account'), chats = tab('Chats');
      expect(chats.top, greaterThanOrEqualTo(124));
      final settings = tab('Settings');
      expect(settings.bottom, size.height - 34);
      expect(account.bottom, settings.top);
      expect(chats.bottom, account.top);
      expect(chats.left, 867);
      expect(account.right, size.width);
      expect(account.height, greaterThanOrEqualTo(44));
      final detail = tester.getRect(
        find.byKey(const ValueKey('mobile-detail')),
      );
      expect(detail.right, chats.left);
      await tester.tapAt(account.centerRight - const Offset(3, 0));
      await tester.pumpAndSettle();
      expect(find.text('Accounts'), findsOneWidget);
      await tester.tapAt(chats.centerLeft + const Offset(3, 0));
      await tester.pumpAndSettle();
      expect(row, findsOneWidget);
      await tester.tap(row);
      await tester.pumpAndSettle();

      // On the open portrait display UIKit reports a top safe inset and a
      // bottom bar preference. Rotate the active room into that geometry.
      const portrait = Size(669, 951);
      tester.view.physicalSize = portrait;
      tester.view.viewPadding = const FakeViewPadding(top: 82, bottom: 34);
      geometry.value = FoldLayout(
        viewSize: portrait,
        supportsReservedRegions: true,
        hingeStatus: FoldHingeStatus.fullyOpen,
        occlusions: const [Rect.fromLTWH(525, 0, 144, 82)],
      );
      await tester.pumpAndSettle();
      final back = find.byKey(const ValueKey('mobile-tab-Back to chats'));
      for (final keyboard in [0.0, 310.0]) {
        tester.view.viewInsets = FakeViewPadding(bottom: keyboard);
        await tester.pumpAndSettle();
        expect(tester.getCenter(title).dx, tester.getCenter(timeline).dx);
        expect(tester.getRect(back).left, tester.getRect(timeline).right);
        expect(tester.getRect(back).top, greaterThanOrEqualTo(82));
        expect(find.byKey(const ValueKey('back-to-chats')), findsNothing);
      }
      tester.view.resetViewInsets();
      await tester.pumpAndSettle();
      await tester.tap(back);
      await tester.pumpAndSettle();
      expect(row.hitTestable(), findsOneWidget);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.iOS),
  );

  testWidgets(
    'side capsules expose labeled actions and mirror their visual placement',
    (tester) async {
      var opened = 0;
      for (final left in [false, true]) {
        await tester.pumpWidget(
          BloatApplication(
            home: Center(
              child: SizedBox(
                width: 84,
                height: 350,
                child: MobileSideNavigation(
                  onLeft: left,
                  selected: MobileDestination.chats,
                  onSelected: (_) {},
                  actions: [
                    (
                      label: 'Threads',
                      icon: CupertinoIcons.bubble_left_bubble_right,
                      onPressed: () => opened++,
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
        final rail = tester.getRect(find.byType(MobileSideNavigation));
        final threads = find.bySemanticsLabel('Threads');
        expect(threads, findsOneWidget);
        expect(find.bySemanticsLabel('Chats'), findsOneWidget);
        expect(find.bySemanticsLabel('Account'), findsOneWidget);
        final symbol = tester.getCenter(
          find.byIcon(CupertinoIcons.bubble_left_bubble_right),
        );
        final chats = tester.getCenter(
          find.byIcon(CupertinoIcons.chat_bubble_2_fill),
        );
        expect(symbol.dx, chats.dx);
        expect(symbol.dx - rail.left, left ? 49 : 35);
        expect(symbol.dy - rail.top, 25);
        expect(rail.bottom - chats.dy, 2.5 * MobileLayout.sideControlExtent);
        await tester.tap(threads);
        await tester.pumpAndSettle();
      }
      expect(opened, 2);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.iOS),
  );

  testWidgets('Duo presents a message action sheet on the tapped pane', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = dual;
    addTearDown(tester.view.reset);
    const fold = Rect.fromLTRB(424, 0, 462, 650);
    final geometry = ValueNotifier(layout([fold]));
    addTearDown(geometry.dispose);
    await tester.pumpWidget(
      BloatApplication(
        builder: (context, child) => FoldLayoutScope(
          source: geometry,
          child: MobileDisplayFeatures(child: child!),
        ),
        home: Builder(
          builder: (context) => Align(
            alignment: Alignment.centerRight,
            child: Builder(
              builder: (source) => CupertinoButton(
                onPressed: () => showBloatActionSheet<void>(
                  context: source,
                  builder: (_) =>
                      const MobileChoiceSheet(title: 'Actions', actions: []),
                ),
                child: const Text('Open actions'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open actions'));
    await tester.pumpAndSettle();
    expect(
      tester.getRect(find.byType(MobileChoiceSheet)).left,
      greaterThanOrEqualTo(fold.right),
    );
    geometry.value = layout([]);
    tester.view.viewPadding = tester.view.padding = const FakeViewPadding(
      right: 91,
      bottom: 30,
    );
    await tester.pumpAndSettle();
    final sheet = tester.getRect(find.byType(MobileChoiceSheet));
    expect(sheet.center.dx, dual.width / 2);
    expect(sheet.bottom, dual.height - 30);
    await tester.drag(find.text('Actions'), const Offset(0, 120));
    await tester.pumpAndSettle();
    expect(find.byType(MobileChoiceSheet), findsNothing);
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets(
    'shared dialogs follow the display, keyboard, and presenting pane',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = dual;
      addTearDown(tester.view.reset);
      final geometry = ValueNotifier(layout([]));
      addTearDown(geometry.dispose);
      final open = find.text('Open dialog');
      await tester.pumpWidget(
        FoldLayoutScope(
          source: geometry,
          child: BloatApplication(
            builder: (_, child) => MobileDisplayFeatures(child: child!),
            home: Align(
              alignment: Alignment.centerRight,
              child: Builder(
                builder: (source) => CupertinoButton(
                  onPressed: () => showBloatDialog<void>(
                    context: source,
                    builder: (_) => const BloatDialog(
                      content: SizedBox(width: 200, height: 90),
                    ),
                  ),
                  child: const Text('Open dialog'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(open);
      await tester.pumpAndSettle();
      final panel = find
          .descendant(
            of: find.byType(BloatDialog),
            matching: find.byType(GlassSurface),
          )
          .first;
      for (final padding in const [
        FakeViewPadding(right: 109, bottom: 26),
        FakeViewPadding(left: 61, top: 18),
      ]) {
        tester.view.viewPadding = tester.view.padding = padding;
        await tester.pumpAndSettle();
        expect(tester.getCenter(panel), dual.center(Offset.zero));
      }
      tester.view.viewInsets = const FakeViewPadding(bottom: 220);
      await tester.pumpAndSettle();
      expect(tester.getCenter(panel), const Offset(450, 215));
      const fold = Rect.fromLTRB(424, 0, 462, 650);
      geometry.value = layout([fold]);
      await tester.pumpAndSettle();
      expect(tester.getCenter(panel), const Offset(681, 215));
      await tester.tapAt(const Offset(30, 100));
      await tester.pumpAndSettle();
      expect(find.byType(BloatDialog), findsNothing);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.iOS),
  );

  testWidgets(
    'notices stay bottom-centered above the keyboard and let taps through outside the banner',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = dual;
      tester.view.viewPadding = const FakeViewPadding(right: 100);
      tester.view.viewInsets = const FakeViewPadding(bottom: 230);
      addTearDown(tester.view.reset);
      var taps = 0;
      await tester.pumpWidget(
        BloatApplication(
          home: Builder(
            builder: (context) => Align(
              alignment: Alignment.topLeft,
              child: CupertinoButton(
                child: const Text('Notify'),
                onPressed: () {
                  taps++;
                  showBloatNotice(context, 'Saved');
                },
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Notify'));
      await tester.pumpAndSettle();
      final rect = tester.getRect(find.widgetWithText(GlassSurface, 'Saved'));
      expect(rect.center.dx, dual.width / 2);
      expect(rect.bottom, dual.height - 230 - 20);
      await tester.tap(find.text('Notify'));
      expect(taps, 2);
      await tester.pump(const Duration(seconds: 6));
    },
    variant: TargetPlatformVariant.only(TargetPlatform.iOS),
  );
  testWidgets(
    'phone keeps Chats visible until tapped, sends, goes back and keeps the filter',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = phone;
      addTearDown(tester.view.reset);
      final controller = ChatController(PreviewBackend())..start();
      addTearDown(controller.dispose);
      final nav = AccountNavigation()
        ..updateAccounts([
          AccountView(
            id: 'one',
            userId: controller.backend.userId,
            controller: controller,
          ),
        ]);
      final geometry = ValueNotifier(FoldLayout.empty);
      try {
        await tester.pumpWidget(
          BloatApplication(
            home: FoldLayoutScope(
              source: geometry,
              child: MobileShell(
                onSettings: (_, _, [_]) {},
                controller: controller,
                navigation: nav,
                onAddAccount: () {},
                onLogout: () async {},
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('message-input')), findsNothing);
        await tester.enterText(find.byType(EditableText), 'studio');
        await tester.pump(const Duration(milliseconds: 200));
        await tester.tap(find.text('Design studio'));
        await tester.pumpAndSettle();
        final field = find.descendant(
          of: find.byKey(const ValueKey('message-input')),
          matching: find.byType(EditableText),
        );
        await tester.enterText(field, 'From the phone');
        await tester.pump();
        await tester.tap(find.byKey(const ValueKey('send-message')));
        await tester.pumpAndSettle();
        expect(controller.timeline.value.messages.last.body, 'From the phone');
        final sentId = controller.timeline.value.messages.last.id;
        await tester.longPress(find.byKey(ValueKey('message-body-$sentId')));
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('message-reaction-bar')),
          findsOneWidget,
        );
        await tester.tap(find.byKey(const ValueKey('quick-reaction-❤️')));
        await tester.pumpAndSettle();
        expect(
          controller.timeline.value.messages.last.reactions.single.key,
          '❤️',
        );
        await tester.longPress(find.byKey(ValueKey('message-body-$sentId')));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Select text'));
        await tester.pumpAndSettle();
        expect(
          find.byType(CupertinoAdaptiveTextSelectionToolbar),
          findsOneWidget,
        );
        await tester.tap(find.text('Copy'));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('back-to-chats')));
        await tester.pumpAndSettle();
        expect(find.text('studio'), findsOneWidget);
        expect(find.text('General'), findsNothing);
        expect(find.byKey(const ValueKey('message-input')), findsNothing);
        expect(controller.visibility.value.messages, isEmpty);
        tester.view.physicalSize = tablet;
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('message-input')), findsOneWidget);
        expect(find.byKey(const ValueKey('back-to-chats')), findsNothing);
        await tester.tap(field);
        await tester.enterText(field, 'Unsent across the fold');
        tester.view.physicalSize = dual;
        for (final fold in [
          const Rect.fromLTRB(420, 0, 460, 650),
          const Rect.fromLTRB(0, 305, 900, 340),
        ]) {
          geometry.value = layout([fold]);
          await tester.pumpAndSettle();
          for (final key in ['mobile-master', 'mobile-detail']) {
            expect(
              tester.getRect(find.byKey(ValueKey(key))).overlaps(fold),
              isFalse,
            );
          }
          expect(
            tester.widget<EditableText>(field).controller.text,
            'Unsent across the fold',
          );
        }
      } finally {
        await tester.pumpWidget(const SizedBox());
        nav.dispose();
        geometry.dispose();
        debugDefaultTargetPlatformOverride = null;
      }
    },
  );
}
