import 'package:bloat/app/bloat_app.dart';
import 'package:bloat/app/mobile_layout.dart';
import 'package:bloat/app/mobile_sheet.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/app/settings_panel.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/preview_backend.dart';
import 'package:bloat/features/timeline/windowed_timeline.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fold_layout/fold_layout.dart';

class _SpaceAccount extends PreviewBackend {
  _SpaceAccount(this.owner, {this.extraSpaces = 0});
  final String owner;
  final int extraSpaces;

  @override
  String get userId => '@$owner:test';

  @override
  Stream<RoomListUpdate> watchRooms() => Stream.value(
    RoomListUpdate(
      status: ConnectionStatus.online,
      rooms: [
        const ChatRoom(
          id: '!shared:test',
          name: 'Shared space',
          isSpace: true,
          spaceChildren: ['!inner:test'],
        ),
        const ChatRoom(
          id: '!inner:test',
          name: 'Inner space',
          isSpace: true,
          spaceChildren: ['!room:test'],
        ),
        ChatRoom(id: '!room:test', name: '$owner room'),
        for (var i = 0; i < extraSpaces; i++)
          ChatRoom(
            id: '!studio-$i:test',
            name: 'Studio ${i.toString().padLeft(2, '0')}',
            isSpace: true,
            spaceChildren: const ['!room:test'],
          ),
      ],
    ),
  );
}

void main() {
  testWidgets(
    'Chats sort tracks activity and explains a search matching only muted rooms',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(390, 844);
      addTearDown(tester.view.reset);
      const channel = EventChannel('fold_layout/layout');
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockStreamHandler(
        channel,
        MockStreamHandler.inline(onListen: (_, _) {}),
      );
      addTearDown(() => messenger.setMockStreamHandler(channel, null));
      final preview = ThreadedPreviewBackend();
      await tester.pumpWidget(BloatApp(initialBackend: preview));
      await tester.pumpAndSettle();

      final sort = find.byKey(const ValueKey('conversation-sort'));
      final muted = find.text('Small victories');
      double top(String name) => tester.getTopLeft(find.text(name)).dy;
      Future<void> openSort() async {
        await tester.tap(sort);
        await tester.pumpAndSettle();
      }

      Finder checkmark(String label) => find.descendant(
        of: find.ancestor(
          of: find.text(label),
          matching: find.byType(MobileSheetAction),
        ),
        matching: find.byIcon(CupertinoIcons.check_mark),
      );

      await openSort();
      expect(checkmark('Favourites first'), findsOneWidget);
      await tester.tap(find.text('Recent activity'));
      await tester.pumpAndSettle();
      expect(muted, findsNothing);
      expect(top('Design studio'), greaterThan(top('General')));
      await preview.sendText('!preview-1:local.preview', 'New activity');
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pumpAndSettle();
      expect(top('Design studio'), lessThan(top('General')));
      await openSort();
      expect(checkmark('Recent activity'), findsOneWidget);
      await tester.tap(find.bySemanticsLabel('Cancel'));
      await tester.pumpAndSettle();
      expect(top('Design studio'), lessThan(top('General')));

      await tester.enterText(find.byType(EditableText), 'small');
      await tester.pumpAndSettle();
      expect(
        find.text('Muted conversations are hidden from Recent activity.'),
        findsOneWidget,
      );
      await tester.tap(find.text('Switch to Favourites first'));
      await tester.pumpAndSettle();
      expect(muted, findsOneWidget);
      expect(find.text('General'), findsNothing);
      await tester.enterText(find.byType(EditableText), '');
      await tester.pumpAndSettle();
      expect(top('General'), lessThan(top('Design studio')));
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    },
    variant: TargetPlatformVariant.only(TargetPlatform.iOS),
  );

  testWidgets(
    'Spaces filter the Chats list and Settings edits the live appearance',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(390, 844);
      tester.view.display.size = tester.view.physicalSize;
      addTearDown(tester.view.display.resetSize);
      addTearDown(tester.view.reset);
      final messenger = tester.binding.defaultBinaryMessenger;
      const channel = EventChannel('fold_layout/layout');
      messenger.setMockStreamHandler(
        channel,
        MockStreamHandler.inline(onListen: (_, _) {}),
      );
      addTearDown(() => messenger.setMockStreamHandler(channel, null));
      await tester.pumpWidget(
        BloatApp(initialBackend: ThreadedPreviewBackend()),
      );
      await tester.pumpAndSettle();
      final spaces = find.byKey(const ValueKey('mobile-spaces'));
      await tester.tap(spaces);
      await tester.pumpAndSettle();
      await tester.tap(find.bySemanticsLabel('Creative studio'));
      await tester.pumpAndSettle();
      expect(find.text('Creative studio'), findsOneWidget);
      expect(find.text('Photography'), findsOneWidget);
      expect(find.text('General'), findsNothing);
      await tester.enterText(find.byType(EditableText), 'design');
      await tester.pumpAndSettle();
      expect(find.text('Design studio'), findsOneWidget);
      expect(find.text('Photography'), findsNothing);
      await tester.enterText(find.byType(EditableText), '');
      await tester.tap(spaces);
      await tester.pumpAndSettle();
      await tester.tap(find.bySemanticsLabel('All conversations'));
      await tester.pumpAndSettle();
      expect(find.text('General'), findsOneWidget);
      await tester.tap(find.bySemanticsLabel('Settings'));
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey('mobile-settings-appearance')),
      );
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('Message spacing'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Message spacing'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Comfortable'));
      await tester.pumpAndSettle();
      expect(find.text('Comfortable'), findsOneWidget);
      await tester.ensureVisible(
        find.byKey(const ValueKey('mobile-theme-picker')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('mobile-theme-picker')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Light'));
      await tester.pumpAndSettle();
      expect(
        BloatTheme.of(tester.element(find.byType(SettingsPanel)))
            .colors
            .brightness,
        Brightness.light,
      );
      await tester.dragFrom(const Offset(1, 300), const Offset(350, 0));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Experimental'));
      await tester.pumpAndSettle();
      expect(find.text('Thread names'), findsWidgets);
      await tester.tap(find.bySemanticsLabel('Back'));
      await tester.pumpAndSettle();
      await tester.tap(find.bySemanticsLabel('Back'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('mobile-tab-Account')));
      await tester.pumpAndSettle();
      expect(find.text('Accounts'), findsOneWidget);
      await tester.tap(find.bySemanticsLabel('Settings'));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('mobile-settings-appearance')),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    },
    variant: TargetPlatformVariant.only(TargetPlatform.iOS),
  );

  testWidgets(
    'phone drawer follows the physical left edge and keeps avatar choices scoped to their account',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(844, 390);
      tester.view.display.size = tester.view.physicalSize;
      tester.view.viewPadding = const FakeViewPadding(
        left: 54,
        right: 54,
        bottom: 21,
      );
      addTearDown(tester.view.reset);
      addTearDown(tester.view.display.resetSize);
      final messenger = tester.binding.defaultBinaryMessenger;
      const channel = EventChannel('fold_layout/layout');
      messenger.setMockStreamHandler(
        channel,
        MockStreamHandler.inline(onListen: (_, _) {}),
      );
      addTearDown(() => messenger.setMockStreamHandler(channel, null));
      await tester.pumpWidget(
        BloatApp(
          initialBackends: [
            _SpaceAccount('first'),
            _SpaceAccount('second', extraSpaces: 24),
          ],
        ),
      );
      await tester.pumpAndSettle();
      final rail = find.byKey(const ValueKey('mobile-spaces-column'));
      final title = find.byKey(const ValueKey('mobile-spaces'));
      final titleX = tester.getTopLeft(title).dx;
      await tester.dragFrom(const Offset(180, 200), const Offset(90, 0));
      await tester.pumpAndSettle();
      expect(rail, findsNothing);

      final drag = await tester.startGesture(const Offset(1, 200));
      await drag.moveBy(const Offset(24, 0));
      await tester.pump();
      expect(
        tester.getTopLeft(title).dx,
        inExclusiveRange(titleX, titleX + 54),
      );
      await drag.moveBy(const Offset(50, 0));
      await drag.up();
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(rail).dx, 54);
      expect(tester.getTopLeft(title).dx, titleX + tester.getSize(rail).width);
      final second = find.bySemanticsLabel('Shared space, @second:test');
      await tester.tap(second);
      await tester.pumpAndSettle();
      expect(rail, findsNothing);
      expect(find.text('second room'), findsOneWidget);
      expect(find.text('first room'), findsNothing);

      Future<void> open() async {
        await tester.tap(title);
        await tester.pumpAndSettle();
        expect(rail, findsOneWidget);
      }

      await open();
      final scrollable = find.descendant(
        of: rail,
        matching: find.byType(Scrollable),
      );
      final list = tester.state<ScrollableState>(scrollable).position;
      await tester.drag(scrollable, const Offset(0, -160));
      await tester.pumpAndSettle();
      expect(list.pixels, greaterThan(0));
      await tester.dragFrom(const Offset(450, 200), const Offset(-90, 0));
      await tester.pumpAndSettle();
      expect(rail, findsNothing);
      await open();
      expect(
        tester.state<ScrollableState>(scrollable).position.pixels,
        greaterThan(0),
      );
      await tester.tap(find.bySemanticsLabel('Close Spaces'));
      await tester.pumpAndSettle();
      expect(find.text('second room').hitTestable(), findsOneWidget);
      await open();
      await tester.longPress(find.bySemanticsLabel('All conversations'));
      await tester.pumpAndSettle();
      final all = find.widgetWithText(CupertinoMenuItem, 'All conversations');
      await tester.tap(all.hitTestable());
      await tester.pumpAndSettle();
      expect(find.text('first room'), findsOneWidget);
      expect(rail, findsNothing);
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    },
    variant: TargetPlatformVariant.only(TargetPlatform.iOS),
  );

  testWidgets(
    'Duo keeps the thread beside Spaces and restores it after a fold in Settings',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(951, 669);
      tester.view.viewPadding = const FakeViewPadding(right: 84, bottom: 34);
      addTearDown(tester.view.reset);
      const channel = EventChannel('fold_layout/layout');
      final messenger = tester.binding.defaultBinaryMessenger;
      late MockStreamHandlerEventSink events;
      void geometry(bool wide) => events.success({
        'width': wide ? 951 : 390,
        'height': wide ? 669 : 844,
        'supported': true,
        'barEdge': wide ? 'right' : 'bottom',
        'divisions': [],
        'occlusions': wide
            ? [
                [867, 0, 84, 124],
              ]
            : [],
      });
      messenger.setMockStreamHandler(
        channel,
        MockStreamHandler.inline(
          onListen: (_, sink) {
            events = sink;
            geometry(true);
          },
        ),
      );
      addTearDown(() => messenger.setMockStreamHandler(channel, null));
      await tester.pumpWidget(
        BloatApp(initialBackend: ThreadedPreviewBackend()),
      );
      await tester.pumpAndSettle();
      Finder tab(String label) => find.byKey(ValueKey('mobile-tab-$label'));
      final spaces = find.byKey(const ValueKey('mobile-spaces-column'));
      expect(find.byKey(const ValueKey('mobile-spaces')), findsNothing);
      final allSpaces = find.descendant(
        of: spaces,
        matching: find.bySemanticsLabel('All conversations'),
      );
      expect(tester.getTopLeft(allSpaces).dy, greaterThanOrEqualTo(28));
      expect(
        tester.getTopLeft(spaces).dx,
        tester.getTopLeft(find.byKey(const ValueKey('mobile-master'))).dx,
      );
      expect(
        tester.getTopRight(spaces).dx,
        lessThanOrEqualTo(tester.getTopLeft(find.text('General')).dx),
      );
      Future<void> checkComposer(String hint) async {
        final bar = find.byKey(const ValueKey('composer-glass'));
        final plus = find.byKey(const ValueKey('mobile-attach'));
        expect(tester.getSize(plus), const Size(44, 44));
        expect(
          tester.getTopRight(plus).dx,
          lessThan(tester.getTopLeft(bar).dx),
        );
        expect(tester.getCenter(plus).dy, closeTo(tester.getCenter(bar).dy, 1));
        final edit = find.descendant(
          of: bar,
          matching: find.byType(EditableText),
        );
        final center = tester.getCenter(bar).dy;
        expect(
          tester.getTopRight(plus).dx,
          lessThan(tester.getTopLeft(edit).dx),
        );
        expect(tester.getCenter(find.text(hint)).dy, closeTo(center, 1));
        await tester.tap(plus);
        await tester.pumpAndSettle();
        expect(find.text('Browse Files'), findsOneWidget);
        expect(find.text('Photo Library'), findsOneWidget);
        await tester.tap(find.bySemanticsLabel('Cancel'));
        await tester.pumpAndSettle();
        await tester.enterText(edit, 'Draft');
        await tester.pump();
        expect(tester.getCenter(edit).dy, closeTo(tester.getCenter(bar).dy, 1));
        await tester.enterText(edit, 'First line\nSecond line');
        await tester.pump();
        expect(tester.getSize(edit).height, greaterThan(30));
        await tester.enterText(edit, '');
        FocusManager.instance.primaryFocus?.unfocus();
        await tester.pumpAndSettle();
      }

      await tester.tap(find.text('General'));
      await tester.pumpAndSettle();
      await checkComposer('Message General');
      final timeline = tester.widget<WindowedTimeline>(
        find.byType(WindowedTimeline),
      );
      final position = timeline.controller.position;
      expect(position.maxScrollExtent, greaterThan(position.minScrollExtent));
      position.jumpTo(
        (position.minScrollExtent + position.maxScrollExtent) / 2,
      );
      await tester.pumpAndSettle();
      final offset = position.pixels;
      await tester.tap(tab('Settings'));
      await tester.pumpAndSettle();
      await tester.tap(tab('Back'));
      await tester.pumpAndSettle();
      expect(timeline.controller.position, same(position));
      expect(position.pixels, closeTo(offset, 0.5));
      await tester.tap(tab('Threads'));
      await tester.pumpAndSettle();
      final root = find.textContaining('Saturday photo walk');
      await tester.tap(root.first);
      await tester.pumpAndSettle();
      final thread = find.byKey(const ValueKey('thread-original'));
      final threadBefore = tester.element(thread);
      await checkComposer('Reply in thread');
      await tester.tap(find.bySemanticsLabel('Creative studio'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('conversation-sort')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Recent activity'));
      await tester.pumpAndSettle();
      expect(find.text('Photography'), findsOneWidget);
      expect(find.text('Weekend plans'), findsNothing);
      expect(tester.element(thread), same(threadBefore));
      await tester.tap(tab('Settings'));
      await tester.pumpAndSettle();
      expect(tab('Back'), findsOneWidget);
      await tester.tap(
        find.byKey(const ValueKey('mobile-settings-experimental')),
      );
      await tester.pumpAndSettle();
      expect(find.text('Experimental features'), findsOneWidget);
      tester.view.physicalSize = const Size(390, 844);
      tester.view.viewPadding = const FakeViewPadding();
      geometry(false);
      await tester.pumpAndSettle();
      expect(find.text('Experimental features'), findsOneWidget);
      tester.view.physicalSize = const Size(951, 669);
      tester.view.viewPadding = const FakeViewPadding(right: 84, bottom: 34);
      geometry(true);
      await tester.pumpAndSettle();
      expect(find.text('Experimental features'), findsOneWidget);
      await tester.tap(tab('Back'));
      await tester.pumpAndSettle();
      expect(tester.element(thread), same(threadBefore));
      expect(find.text('Photography'), findsOneWidget);
      await tester.tap(tab('Settings'));
      await tester.pumpAndSettle();
      await tester.tap(tab('Account'));
      await tester.pumpAndSettle();
      expect(find.text('Sign out'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    },
    variant: TargetPlatformVariant.only(TargetPlatform.iOS),
  );

  testWidgets(
    'folded Duo anchors Spaces to the Chats title and filters by account',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(470, 669);
      tester.view.viewPadding = const FakeViewPadding(right: 84, bottom: 34);
      addTearDown(tester.view.reset);
      final messenger = tester.binding.defaultBinaryMessenger;
      const channel = EventChannel('fold_layout/layout');
      messenger.setMockStreamHandler(
        channel,
        MockStreamHandler.inline(
          onListen: (_, sink) => sink.success({
            'width': 470,
            'height': 669,
            'supported': true,
            'barEdge': 'right',
            'hingeStatus': 'closed',
            'divisions': [],
            'occlusions': [
              [386, 0, 84, 140],
            ],
          }),
        ),
      );
      addTearDown(() => messenger.setMockStreamHandler(channel, null));
      await tester.pumpWidget(
        BloatApp(
          initialBackends: [
            _SpaceAccount('first'),
            _SpaceAccount('second', extraSpaces: 24),
          ],
        ),
      );
      await tester.pumpAndSettle();
      final spaces = find.byKey(const ValueKey('mobile-spaces'));
      final sort = find.byKey(const ValueKey('conversation-sort'));
      final all = find.widgetWithText(CupertinoMenuItem, 'All conversations');
      final filter = tester.getRect(find.byType(CupertinoSearchTextField));
      expect(
        find.descendant(of: spaces, matching: find.text('Chats')),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: spaces,
          matching: find.byIcon(CupertinoIcons.chevron_down),
        ),
        findsOneWidget,
      );
      expect(tester.getSize(spaces).height, greaterThanOrEqualTo(44));
      expect(
        tester.getTopRight(spaces).dx,
        lessThan(tester.getTopLeft(sort).dx),
      );
      await tester.enterText(find.byType(EditableText), 'room');
      await tester.tap(spaces);
      await tester.pumpAndSettle();
      final firstItem = tester.getRect(all);
      expect(
        firstItem.top,
        greaterThanOrEqualTo(tester.getBottomLeft(spaces).dy - 1),
      );
      expect(firstItem.left, closeTo(tester.getTopLeft(spaces).dx, 12));
      expect(firstItem.right, lessThan(filter.right));
      await tester.tapAt(Offset(filter.right - 5, firstItem.center.dy));
      await tester.pumpAndSettle();
      expect(all, findsNothing);
      expect(find.text('room'), findsOneWidget);
      await tester.tap(spaces);
      await tester.pumpAndSettle();
      expect(find.text('Shared space'), findsNWidgets(2));
      final second = find.ancestor(
        of: find.text('@second:test'),
        matching: find.byType(CupertinoMenuItem),
      );
      await tester.tap(
        find.descendant(of: second, matching: find.text('Shared space')),
      );
      await tester.pumpAndSettle();
      expect(find.text('second room'), findsOneWidget);
      expect(find.text('first room'), findsNothing);
      expect(
        find.bySemanticsLabel('Choose a Space, Shared space'),
        findsOneWidget,
      );
      expect(find.text('room'), findsOneWidget);
      await tester.tap(spaces);
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.text('Studio 23'),
        180,
        scrollable: find
            .ancestor(of: all, matching: find.byType(Scrollable))
            .first,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Studio 23'));
      await tester.pumpAndSettle();
      expect(find.text('Studio 23'), findsOneWidget);
      expect(all, findsNothing);
      await tester.tap(spaces);
      await tester.pumpAndSettle();
      await tester.tap(find.text('All conversations'));
      await tester.pumpAndSettle();
      expect(find.text('first room'), findsOneWidget);
      expect(find.text('second room'), findsOneWidget);
      expect(
        find.bySemanticsLabel('Choose a Space, All conversations'),
        findsOneWidget,
      );
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    },
    variant: TargetPlatformVariant.only(TargetPlatform.iOS),
  );

  testWidgets(
    'only a closed hinge requests portrait and reopening restores the system policy',
    (tester) async {
      final source = ValueNotifier(FoldLayout.empty);
      addTearDown(source.dispose);
      final requests = <Object?>[];
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'SystemChrome.setPreferredOrientations') {
          requests.add(call.arguments);
        }
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );
      await tester.pumpWidget(
        MediaQuery(
          data: const MediaQueryData(),
          child: FoldLayoutScope(
            source: source,
            child: const MobileDisplayFeatures(child: SizedBox()),
          ),
        ),
      );
      Future<void> pose(FoldHingeStatus status, {double width = 400}) async {
        source.value = FoldLayout(
          viewSize: Size(width, 650),
          supportsReservedRegions: true,
          hingeStatus: status,
        );
        await tester.pump();
      }

      await pose(FoldHingeStatus.unknown);
      await pose(FoldHingeStatus.fullyOpen);
      expect(requests, isEmpty);
      await pose(FoldHingeStatus.closed);
      await pose(FoldHingeStatus.closed, width: 600);
      await pose(FoldHingeStatus.partiallyOpen);
      expect(requests, [
        [DeviceOrientation.portraitUp.toString()],
        [],
      ]);
      await pose(FoldHingeStatus.closed);
      await tester.pumpWidget(const SizedBox());
      expect(requests.last, isEmpty);
    },
  );
}
