import 'dart:async';

import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glass/glass.dart';

import 'chat_controller_test.dart' show ControlledBackend, firstRoom;

void main() {
  for (final failOnOpened in [false, true]) {
    testWidgets(
      'menu ${failOnOpened ? 'opening callback' : 'construction'} failure releases only its own visibility hold and allows retry',
      (tester) async {
        final controller = ChatController(ControlledBackend());
        controller.attachmentComposer.value = firstRoom.id;
        VoidCallback? revealMenu;
        final revealOuter = controller.obscureConversation();
        addTearDown(() async {
          revealMenu?.call();
          revealOuter();
          await tester.pumpWidget(const SizedBox.shrink());
          await controller.dispose();
        });
        final failure = StateError('Synthetic menu opening failure');
        final errors = <Object>[];
        var fail = true, opened = 0, canceled = 0, selected = 0;
        await tester.pumpWidget(
          BloatApplication(
            home: Center(
              child: BloatMenuButton<String>(
                child: const Text('Open menu'),
                onOpened: () {
                  opened++;
                  revealMenu = controller.obscureConversation();
                  if (fail && failOnOpened) throw failure;
                },
                onCanceled: () {
                  canceled++;
                  revealMenu?.call();
                },
                onSelected: (_) {
                  selected++;
                  revealMenu?.call();
                },
                itemBuilder: (_) {
                  if (fail && !failOnOpened) throw failure;
                  return const [
                    BloatMenuItem(value: 'action', child: Text('One action')),
                  ];
                },
              ),
            ),
          ),
        );
        final opener = tester.widget<GlassButton>(
          find.descendant(
            of: find.byType(BloatMenuButton<String>),
            matching: find.byType(GlassButton),
          ),
        );
        runZonedGuarded(opener.onPressed!, (error, _) => errors.add(error));
        await tester.pump();
        expect(errors, [same(failure)]);
        expect(canceled, 1);
        expect(selected, 0);
        expect(controller.conversationObscured.value, isTrue);
        expect(controller.attachmentDrops.current, isNull);
        revealOuter();
        expect(controller.conversationObscured.value, isFalse);
        expect(controller.attachmentDrops.current?.target, firstRoom.id);

        fail = false;
        await tester.tap(find.text('Open menu'));
        await tester.pumpAndSettle();
        expect(opened, 2);
        expect(controller.conversationObscured.value, isTrue);
        expect(controller.attachmentDrops.current, isNull);
        await tester.tap(find.text('One action'));
        await tester.pumpAndSettle();
        expect(selected, 1);
        expect(canceled, 1);
        expect(controller.conversationObscured.value, isFalse);
        expect(controller.attachmentDrops.current?.target, firstRoom.id);
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets(
    'menu completion after opener disposal cancels and releases its hold',
    (tester) async {
      final controller = ChatController(ControlledBackend());
      final visible = ValueNotifier(true);
      VoidCallback? revealMenu;
      var selected = 0, canceled = 0;
      addTearDown(() async {
        revealMenu?.call();
        await tester.pumpWidget(const SizedBox.shrink());
        visible.dispose();
        await controller.dispose();
      });
      await tester.pumpWidget(
        BloatApplication(
          home: ValueListenableBuilder<bool>(
            valueListenable: visible,
            builder: (_, show, _) => show
                ? Center(
                    child: BloatMenuButton<String>(
                      child: const Text('Open menu'),
                      onOpened: () =>
                          revealMenu = controller.obscureConversation(),
                      onCanceled: () {
                        canceled++;
                        revealMenu?.call();
                      },
                      onSelected: (_) => selected++,
                      itemBuilder: (_) => const [
                        BloatMenuItem(
                          value: 'action',
                          child: Text('One action'),
                        ),
                      ],
                    ),
                  )
                : const SizedBox.shrink(),
          ),
        ),
      );
      final navigator = Navigator.of(
        tester.element(find.byType(BloatMenuButton<String>)),
      );
      await tester.tap(find.text('Open menu'));
      await tester.pumpAndSettle();
      expect(controller.conversationObscured.value, isTrue);
      visible.value = false;
      await tester.pump();
      expect(find.byType(BloatMenuButton<String>), findsNothing);
      navigator.pop('action');
      await tester.pumpAndSettle();
      expect(selected, 0);
      expect(canceled, 1);
      expect(controller.conversationObscured.value, isFalse);
      expect(tester.takeException(), isNull);
    },
  );
}
