import 'package:bloat/app/desktop_shell.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/thread_backend.dart';
import 'package:bloat/features/threads/thread_sidebar.dart';
import 'package:bloat/features/timeline/timeline_layout.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glass/glass.dart';

import 'chat_controller_test.dart';
import 'concurrent_threads_test.dart';
import 'thread_overview_test.dart' show entry;
import 'thread_panes_test.dart' show settleController;
import 'support/glass_finders.dart';
import 'support/generic_platform.dart';

void main() {
  useGenericPlatform();
  genericTestWidgets(
    'compact thread rows keep both senders and their security actions identifiable',
    (tester) async {
      const starter = '@alex:design.example.org',
          replier = '@alex:chat.example.net';
      const rootWarning = MessageAuthenticity.unknownDevice;
      const replyWarning = MessageAuthenticity.sentInClear;
      final thread = ThreadOverviewEntry(
        root: ThreadMessagePreview(
          eventId: r'$topic',
          senderName: 'Alex ($starter)',
          senderId: starter,
          authenticity: rootWarning,
          body: 'Design\n\nreview',
          timestamp: DateTime(2026),
        ),
        latest: ThreadMessagePreview(
          eventId: r'$reply',
          senderName: 'Alex ($replier)',
          senderId: replier,
          authenticity: replyWarning,
          body: 'Ready\nto share',
          timestamp: DateTime(2026, 2),
        ),
        replyCount: 14,
        unreadCount: 7,
        mentionCount: 2,
      );
      final backend = PaneBackend()
        ..overviewPage = ThreadOverviewPage([thread]);
      final main = ChatController(backend)..start();
      final layout = TimelineLayout();
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      tester.platformDispatcher.textScaleFactorTestValue = 1.6;
      await main.selectRoom(firstRoom);
      backend.publish(main, 'Room timeline');
      main.showThreads();
      await tester.pumpWidget(
        BloatApplication(
          home: Center(
            child: SizedBox(
              width: 300,
              child: ThreadSidebar(controller: main, layout: layout),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final title = find.text('Design review'),
          preview = find.text('Ready to share');
      expect(
        tester.getTopLeft(title).dy,
        lessThan(tester.getTopLeft(preview).dy),
      );
      expect(find.text('2 mentions'), findsOneWidget);
      for (final label in ['By Alex ($starter)', 'Alex ($replier)']) {
        expect(tester.widget<Text>(find.text(label)).maxLines, isNull);
      }
      for (final (warning, sender) in [
        (rootWarning, starter),
        (replyWarning, replier),
      ]) {
        await tester.tap(findGlassTooltip(warning.warning!));
        await tester.pumpAndSettle();
        expect(find.text('Sender: $sender'), findsOneWidget);
        expect(main.threadPanel.value, isNull);
        await tester.tap(find.text('Done'));
        await tester.pumpAndSettle();
      }
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      await settleController(tester, main.dispose());
      layout.dispose();
    },
  );

  genericTestWidgets(
    'overview, thread and back retain separate drafts and do not expose hidden replies',
    (tester) async {
      final highlightStrategy = FocusManager.instance.highlightStrategy;
      FocusManager.instance.highlightStrategy =
          FocusHighlightStrategy.alwaysTraditional;
      addTearDown(
        () => FocusManager.instance.highlightStrategy = highlightStrategy,
      );
      tester.view.physicalSize = const Size(1320, 820);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      final backend = PaneBackend()
        ..overviewPage = ThreadOverviewPage([
          ThreadOverviewEntry(
            root: entry(r'$root').root,
            latest: entry(r'$root').latest,
            replyCount: 3,
            unreadCount: 2,
          ),
        ]);
      final main = ChatController(backend)..start();
      await main.selectRoom(firstRoom);
      backend.publish(main, 'Main room');
      await tester.pumpWidget(
        BloatApplication(
          home: DesktopShell(
            controller: main,
            onLogout: () async {},
            onToggleTheme: () {},
          ),
        ),
      );
      await tester.pumpAndSettle();
      final input = find.byKey(const ValueKey('message-input'));
      await tester.enterText(input, 'Main draft');
      final generation = main.timelineGeneration;
      await tester.tap(findGlassTooltip('Threads'));
      await tester.pumpAndSettle();
      await tester.tap(findGlassTooltip('Threads'));
      await tester.pumpAndSettle();
      final threadsButton = find.descendant(
        of: findGlassTooltip('Threads'),
        matching: find.byType(GlassButton),
      );
      final paint =
          tester
                  .widget<DecoratedBox>(
                    find
                        .descendant(
                          of: threadsButton,
                          matching: find.byType(DecoratedBox),
                        )
                        .first,
                  )
                  .decoration
              as BoxDecoration;
      expect(
        paint.border,
        isNull,
        reason: 'Opening the sidebar by pointer must not leave the toolbar button highlighted.',
      );
      expect(find.byKey(const ValueKey('thread-overview')), findsOneWidget);
      expect(find.text('An original message'), findsOneWidget);
      expect(find.text('2026-10-31 00:00:00'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('thread-sort')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Creation date'));
      await tester.pumpAndSettle();
      expect(main.workspace.threadSort, ThreadSort.creationDate);
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('thread-overview')),
          matching: find.text('2026-01-01 00:00:00'),
        ),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const ValueKey('thread-sort')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Recent activity'));
      await tester.pumpAndSettle();
      expect(main.workspace.threadSort, ThreadSort.recentActivity);
      expect(find.text('2 unread'), findsOneWidget);
      expect(find.text('Main room'), findsOneWidget);
      expect(main.timelineGeneration, generation);
      expect(main.threadPanel.value, isNull);
      await tester.tap(find.byKey(const ValueKey(r'thread-summary-$root')));
      await settleController(tester, main.openThread(firstRoom, r'$root'));
      final pane = main.threadPanel.value!;
      ChatMessage message(String id, String body, {String? root}) =>
          ChatMessage(
            id: id,
            eventId: id,
            threadRootId: root,
            senderId: '@peer:test',
            senderName: 'Peer',
            body: body,
            timestamp: DateTime(2026),
          );
      backend.views.single.timelines[pane.timelineGeneration]!.add(
        TimelineBatch(
          subscriptionId: pane.timelineGeneration,
          sequence: 0,
          messages: [
            message(r'$root', 'An original message'),
            message(r'$reply', 'A thread reply', root: r'$root'),
          ],
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('thread-original')), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('thread-original')),
          matching: find.text('2026-01-01 00:00:00'),
        ),
        findsOneWidget,
      );
      expect(find.text('An original message'), findsOneWidget);
      expect(find.text('A thread reply'), findsOneWidget);
      expect(find.text('Main room'), findsOneWidget);
      final panel = find.byKey(const ValueKey('thread-panel'));
      final threadInput = find.descendant(of: panel, matching: input);
      expect(
        tester.widget<BloatTextField>(threadInput).focusNode!.hasFocus,
        isTrue,
      );
      final threadGeneration = pane.timelineGeneration;
      final origin = find.byKey(const ValueKey('thread-original'));
      final originSize = tester.getSize(origin);
      await pane.navigateToEvent(firstRoom, r'$root');
      await tester.pump();
      expect(tester.getSize(origin), originSize);
      expect(tester.widget<Container>(origin).foregroundDecoration, isNotNull);
      await pane.navigateToEvent(firstRoom, r'$reply');
      await tester.pumpAndSettle();
      expect(pane.timelineGeneration, threadGeneration);
      expect(find.text('A thread reply'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.enterText(threadInput, 'Thread draft');
      await tester.tap(findGlassTooltip('All threads'));
      await tester.pumpAndSettle();
      expect(find.text('A thread reply'), findsNothing);
      expect(pane.visibility.value.messages, isEmpty);
      final hiddenInput = find.descendant(
        of: panel,
        matching: find.byKey(
          const ValueKey('message-input'),
          skipOffstage: false,
        ),
        skipOffstage: false,
      );
      final hiddenThreadField = find.byWidgetPredicate(
        (w) => w is BloatTextField && w.controller?.text == 'Thread draft',
        skipOffstage: false,
      );
      expect(
        tester.widget<BloatTextField>(hiddenThreadField).focusNode!.hasFocus,
        isFalse,
      );
      expect(hiddenInput.evaluate(), isNotEmpty);
      await tester.tap(find.byKey(const ValueKey(r'thread-summary-$root')));
      await tester.pumpAndSettle();
      expect(main.threadPanel.value, same(pane));
      expect(
        tester.widget<BloatTextField>(threadInput).controller!.text,
        'Thread draft',
      );
      expect(main.draftFor(firstRoom.id), 'Main draft');
      tester.view.physicalSize = const Size(760, 700);
      tester.platformDispatcher.textScaleFactorTestValue = 2;
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(main.visibility.value.messages, isEmpty);
      await tester.tap(findGlassTooltip('All threads'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(pane.visibility.value.messages, isEmpty);
      await tester.tap(findGlassTooltip('Close sidebar'));
      await settleController(tester, main.closeThread());
      await tester.pumpAndSettle();
      expect(main.threadSidebarOpen.value, isFalse);
      await tester.pumpWidget(const SizedBox());
      await settleController(tester, main.dispose());
    },
  );
}
