import 'package:bloat/app/mobile_layout.dart';
import 'package:bloat/app/mobile_shell.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/account_navigation.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/preview_backend.dart';
import 'package:duo_ui/duo_ui.dart';
import 'package:flutter/foundation.dart'
    show debugDefaultTargetPlatformOverride;
import 'package:flutter_test/flutter_test.dart';

void main() {
  const phone = Size(390, 844);
  const tablet = Size(1024, 768);
  const dual = Size(900, 650);
  DuoLayout layout(
    List<Rect> divisions, {
    DuoBarEdge barEdge = DuoBarEdge.right,
    List<Rect> cameras = const [],
  }) => DuoLayout(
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
    final rooms = MobileLayout.resolve(phone, media, DuoLayout.empty);
    expect(rooms.primary, const Rect.fromLTRB(0, 54, 390, 758));
    expect(rooms.detail, isNull);
    expect(rooms.bar, const Rect.fromLTRB(0, 758, 390, 810));
    final chat = MobileLayout.resolve(
      phone,
      media.copyWith(viewInsets: const EdgeInsets.only(bottom: 310)),
      DuoLayout.empty,
      detailOpen: true,
    );
    expect(chat.primary, const Rect.fromLTRB(0, 54, 390, 534));
    expect(chat.bar, isNull);
  });
  test('iPad multitasking switches with available window width', () {
    final wide = MobileLayout.resolve(
      tablet,
      const MediaQueryData(),
      DuoLayout.empty,
    );
    expect(wide.primary.right, wide.detail!.left);
    final narrow = MobileLayout.resolve(
      const Size(430, 768),
      const MediaQueryData(),
      DuoLayout.empty,
    );
    expect(narrow.detail, isNull);
  });
  test('Duo keeps nav, rooms and composer outside fold and inner camera', () {
    const hinge = Rect.fromLTRB(424, 0, 462, 650);
    const camera = Rect.fromLTRB(845, 0, 900, 90);
    for (final edge in [DuoBarEdge.left, DuoBarEdge.right, DuoBarEdge.bottom]) {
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
        builder: (context, child) => DuoLayoutScope(
          source: geometry,
          child: MobileDisplayFeatures(child: child!),
        ),
        home: Builder(
          builder: (context) => Center(
            child: CupertinoButton(
              onPressed: () => showCupertinoModalPopup<void>(
                context: context,
                anchorPoint: const Offset(700, 300),
                builder: (_) =>
                    const CupertinoActionSheet(title: Text('Actions')),
              ),
              child: const Text('Open actions'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open actions'));
    await tester.pumpAndSettle();
    expect(
      tester.getRect(find.byType(CupertinoActionSheet)).left,
      greaterThanOrEqualTo(fold.right),
    );
  });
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
      final geometry = ValueNotifier(DuoLayout.empty);
      try {
        await tester.pumpWidget(
          BloatApplication(
            home: DuoLayoutScope(
              source: geometry,
              child: MobileShell(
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
        expect(find.byType(CupertinoActionSheet), findsOneWidget);
        await tester.tap(find.text('Cancel'));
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
