import 'dart:async';

import 'package:bloat/app/bloat_app.dart';
import 'package:bloat/app/desktop_shell.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/features/about/licenses_panel.dart';
import 'package:bloat/features/composer/poll_dialog.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'chat_controller_test.dart' show firstRoom;
import 'polls_test.dart' show PollTestBackend;
import 'support/generic_platform.dart';

class _PollFixture {
  final gate = Completer<void>();
  final backend = PollTestBackend();
  late final ChatController controller;
  late final NavigatorState navigator;
  late final ModalRoute<dynamic> route;
  late final Future<void> completion;
  bool closed = false;

  Future<void> open(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1180, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    backend.gate = gate;
    addTearDown(() async {
      if (!gate.isCompleted) gate.complete();
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    });
    await tester.pumpWidget(BloatApp(initialBackend: backend));
    await tester.pumpAndSettle();
    final shell = tester.widget<DesktopShell>(find.byType(DesktopShell));
    controller = shell.controller;
    completion = showPollDialog(
      tester.element(find.byType(DesktopShell)),
      controller,
      firstRoom.id,
    ).then((_) => closed = true);
    await tester.pumpAndSettle();
    final context = tester.element(find.byType(PollDialog));
    navigator = Navigator.of(context);
    route = ModalRoute.of(context)!;
    await enter(tester, 'Question', 'Lunch?');
    await enter(tester, 'Answer 1', 'Pizza');
    await enter(tester, 'Answer 2', 'Soup');
    await tester.tap(find.text('Create poll'));
    await tester.pump();
    expect(backend.created!.$1, 'Lunch?');
    expect(backend.created!.$2, ['Pizza', 'Soup']);
    expect(find.text('Creating…'), findsOneWidget);
    expect(closed, isFalse);
    expect(controller.conversationObscured.value, isTrue);
  }

  Finder field(String label) => find.descendant(
    of: find.byWidgetPredicate(
      (widget) => widget is BloatTextField && widget.label == label,
    ),
    matching: find.byType(EditableText),
  );

  Future<void> enter(WidgetTester tester, String label, String text) =>
      tester.enterText(field(label), text);

  Future<void> coverWithAbout(WidgetTester tester) async {
    ByteData? reply;
    await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
      'dev.slopbot.bloat/about',
      const StandardMethodCodec().encodeMethodCall(const MethodCall('show')),
      (value) => reply = value,
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(const StandardMethodCodec().decodeEnvelope(reply!), isTrue);
    expect(find.byType(LicensesPanel), findsOneWidget);
    expect(route.isCurrent, isFalse);
    expect(route.isActive, isTrue);
  }

  Future<void> closeAbout(WidgetTester tester) async {
    Navigator.of(tester.element(find.byType(LicensesPanel))).pop();
    await tester.pumpAndSettle();
    expect(find.byType(LicensesPanel), findsNothing);
  }
}

void main() {
  useGenericPlatform();
  genericTestWidgets(
    'poll success closes its own route underneath native About',
    (tester) async {
      final fixture = _PollFixture();
      await fixture.open(tester);
      await fixture.coverWithAbout(tester);
      fixture.gate.complete();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byType(LicensesPanel), findsOneWidget);
      expect(find.byType(PollDialog, skipOffstage: false), findsNothing);
      expect(fixture.closed, isTrue);
      await fixture.completion;
      // About keeps its own visibility hold after the poll releases its hold.
      expect(fixture.controller.conversationObscured.value, isTrue);
      await fixture.closeAbout(tester);
      expect(fixture.controller.conversationObscured.value, isFalse);
      expect(tester.takeException(), isNull);
    },
  );

  genericTestWidgets(
    'uncovered poll success closes and releases its visibility hold',
    (tester) async {
      final fixture = _PollFixture();
      await fixture.open(tester);
      fixture.gate.complete();
      await tester.pumpAndSettle();
      expect(find.byType(PollDialog, skipOffstage: false), findsNothing);
      expect(fixture.closed, isTrue);
      await fixture.completion;
      expect(fixture.controller.conversationObscured.value, isFalse);
      expect(tester.takeException(), isNull);
    },
  );

  genericTestWidgets(
    'covered poll failure retains editable input for a retry',
    (tester) async {
      final fixture = _PollFixture();
      await fixture.open(tester);
      await fixture.coverWithAbout(tester);
      fixture.gate.completeError(const ChatFailure('Could not save the poll.'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byType(LicensesPanel), findsOneWidget);
      expect(fixture.closed, isFalse);
      await fixture.closeAbout(tester);
      expect(find.byType(PollDialog), findsOneWidget);
      expect(find.text('Could not save the poll.'), findsOneWidget);
      expect(
        tester.widget<EditableText>(fixture.field('Question')).controller.text,
        'Lunch?',
      );
      expect(
        tester.widget<EditableText>(fixture.field('Answer 1')).controller.text,
        'Pizza',
      );
      expect(
        tester.widget<EditableText>(fixture.field('Answer 2')).controller.text,
        'Soup',
      );
      expect(fixture.controller.conversationObscured.value, isTrue);
      fixture.backend.gate = null;
      await fixture.enter(tester, 'Question', 'Brunch?');
      await tester.tap(find.text('Create poll'));
      await tester.pumpAndSettle();
      expect(fixture.backend.created!.$1, 'Brunch?');
      expect(find.byType(PollDialog, skipOffstage: false), findsNothing);
      expect(fixture.closed, isTrue);
      expect(fixture.controller.conversationObscured.value, isFalse);
      expect(tester.takeException(), isNull);
    },
  );

  genericTestWidgets(
    'completion after poll route removal preserves native About',
    (tester) async {
      final fixture = _PollFixture();
      await fixture.open(tester);
      await fixture.coverWithAbout(tester);
      fixture.navigator.removeRoute(fixture.route);
      fixture.gate.complete();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byType(LicensesPanel), findsOneWidget);
      expect(find.byType(PollDialog, skipOffstage: false), findsNothing);
      expect(fixture.closed, isTrue);
      expect(fixture.controller.conversationObscured.value, isTrue);
      await fixture.closeAbout(tester);
      expect(fixture.controller.conversationObscured.value, isFalse);
      expect(tester.takeException(), isNull);
    },
  );
}
