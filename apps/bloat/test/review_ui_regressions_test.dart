import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glass/glass.dart';

import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/app/glass_widgets.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/features/composer/message_composer.dart';
import 'package:bloat/features/timeline/conversation_view.dart';
import 'package:bloat/features/timeline/timeline_layout.dart';

import 'chat_controller_test.dart' show firstRoom;
import 'concurrent_threads_test.dart' show PaneBackend;
import 'thread_panes_test.dart' show settleController;
import 'room_directory_widget_test.dart' show DirectoryFake, frames, open;

void main() {
  testWidgets('mention selection survives a normal mouse press interval', (
    tester,
  ) async {
    final backend = DirectoryFake();
    final controller = ChatController(backend);
    await open(
      tester,
      MessageComposer(controller: controller, room: firstRoom),
    );
    final field = find.byKey(const ValueKey('message-input'));
    await tester.enterText(field, '@ali');
    await frames(tester);
    final suggestion = find.byKey(const ValueKey('mention-@ali:test'));
    final point = tester.getCenter(suggestion);
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: point);
    await mouse.down(point);
    await tester.pump(const Duration(milliseconds: 80));
    expect(suggestion, findsOneWidget);
    expect(tester.widget<BloatTextField>(field).focusNode!.hasFocus, isTrue);
    await mouse.up();
    await frames(tester);
    expect(tester.widget<BloatTextField>(field).controller!.text, '@ali:test ');
    await tester.pumpWidget(const SizedBox());
    await tester.runAsync(controller.dispose);
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  for (final value in ['', 'existing value']) {
    testWidgets(
      'editable field keeps its accessible label with value "$value"',
      (tester) async {
        final semantics = tester.ensureSemantics();
        final controller = TextEditingController(text: value);
        addTearDown(controller.dispose);
        await tester.pumpWidget(
          BloatApplication(
            home: Center(
              child: SizedBox(
                width: 300,
                child: BloatTextField(
                  label: 'Homeserver',
                  controller: controller,
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final data = tester
            .getSemantics(find.byType(EditableText))
            .getSemanticsData();
        expect(data.label, contains('Homeserver'));
        expect(data.value, value);
        await tester.pumpWidget(const SizedBox());
        semantics.dispose();
      },
    );
  }

  for (final obscure in [false, true]) {
    for (final populated in [false, true]) {
      for (final focused in [false, true]) {
        testWidgets(
          'password field and suffix stay separately accessible: obscure=$obscure populated=$populated focused=$focused',
          (tester) async {
            final semantics = tester.ensureSemantics();
            final value = populated ? 'synthetic password' : '';
            final controller = TextEditingController(text: value);
            final focus = FocusNode();
            var clicks = 0;
            await tester.pumpWidget(
              BloatApplication(
                home: Center(
                  child: SizedBox(
                    width: 300,
                    child: BloatTextField(
                      label: 'Password',
                      controller: controller,
                      focusNode: focus,
                      obscureText: obscure,
                      leading: const Icon(CupertinoIcons.lock),
                      trailing: BloatIconButton(
                        tooltip: 'Toggle password visibility',
                        onPressed: () => clicks++,
                        icon: const Icon(CupertinoIcons.eye),
                      ),
                    ),
                  ),
                ),
              ),
            );
            if (focused) focus.requestFocus();
            await tester.pumpAndSettle();
            final owner =
                tester.binding.renderViews.single.owner!.semanticsOwner!;
            final nodes = <SemanticsNode>[];
            void collect(SemanticsNode node) {
              nodes.add(node);
              node.visitChildren((child) {
                collect(child);
                return true;
              });
            }

            collect(owner.rootSemanticsNode!);
            final field = nodes.singleWhere(
              (node) => node.getSemanticsData().flagsCollection.isTextField,
            );
            final button = nodes.singleWhere(
              (node) =>
                  node.getSemanticsData().flagsCollection.isButton &&
                  node.getSemanticsData().label == 'Toggle password visibility',
            );
            final data = field.getSemanticsData();
            expect(data.label, contains('Password'));
            expect(data.value, obscure ? '•' * value.length : value);
            expect(button.id, isNot(field.id));
            expect(
              button.getSemanticsData().hasAction(SemanticsAction.tap),
              isTrue,
            );
            owner.performAction(button.id, SemanticsAction.tap);
            await tester.pump();
            expect(clicks, 1);
            await tester.pumpWidget(const SizedBox());
            semantics.dispose();
            controller.dispose();
            focus.dispose();
          },
          variant: TargetPlatformVariant.only(TargetPlatform.macOS),
        );
      }
    }
  }

  testWidgets('keyboard End and Home reveal the focused menu action', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(800, 540);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    int? selected;
    await tester.pumpWidget(
      BloatApplication(
        home: Center(
          child: BloatMenuButton<int>(
            icon: const Icon(CupertinoIcons.ellipsis),
            onSelected: (value) => selected = value,
            itemBuilder: (_) => List.generate(
              25,
              (i) => BloatMenuItem(value: i, child: Text('Action $i')),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.byType(BloatMenuButton<int>));
    await tester.pumpAndSettle();
    Future<void> focusAndCheck(LogicalKeyboardKey key, int index) async {
      await tester.sendKeyEvent(key);
      await tester.pumpAndSettle();
      final button = find.ancestor(
        of: find.text('Action $index'),
        matching: find.byType(GlassButton),
      );
      expect(tester.widget<GlassButton>(button).focusNode!.hasFocus, isTrue);
      final rect = tester.getRect(button);
      expect(rect.top, greaterThanOrEqualTo(0));
      expect(rect.bottom, lessThanOrEqualTo(540));
    }

    await focusAndCheck(LogicalKeyboardKey.end, 24);
    await focusAndCheck(LogicalKeyboardKey.home, 0);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(selected, 0);
    await tester.pumpWidget(const SizedBox());
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  testWidgets(
    'revealing an already mounted thread reply shows and clears its indicator',
    (tester) async {
      final backend = PaneBackend();
      final main = ChatController(backend)..start();
      final layout = TimelineLayout();
      await settleController(tester, main.selectRoom(firstRoom));
      await settleController(tester, main.openThread(firstRoom, r'$root'));
      final pane = main.threadPanel.value!;
      final view = backend.views.single;
      view.timelines[pane.timelineGeneration]!.add(
        TimelineBatch(
          subscriptionId: pane.timelineGeneration,
          sequence: 0,
          messages: [
            for (final event in [r'$root', r'$b', r'$c'])
              ChatMessage(
                id: event,
                eventId: event,
                senderId: '@peer:test',
                senderName: 'Peer',
                body: event,
                timestamp: DateTime(2026),
              ),
          ],
        ),
      );
      await tester.pump();
      await tester.pumpWidget(
        BloatApplication(
          home: SizedBox(
            width: 700,
            height: 500,
            child: ConversationView(
              controller: pane,
              state: pane.timeline.value,
              layout: layout,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final indicator = find.byKey(const ValueKey(r'target-message-$b'));
      expect(indicator, findsNothing);
      await pane.navigateToEvent(firstRoom, r'$b');
      await tester.pump();
      expect(indicator, findsOneWidget);
      await tester.pump(const Duration(milliseconds: 1500));
      await tester.pumpAndSettle();
      expect(indicator, findsNothing);
      await tester.pumpWidget(const SizedBox());
      await settleController(tester, main.dispose());
      layout.dispose();
    },
  );
}
