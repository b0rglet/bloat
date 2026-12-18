import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/call_backend.dart';
import 'package:bloat/core/call_coordinator.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/features/calls/call_bar.dart';
import 'package:flutter_test/flutter_test.dart';

import 'call_coordinator_test.dart' show FakeCallBackend, connected;
import 'support/generic_platform.dart';
import 'support/glass_finders.dart';

/// Stream events reach the bar after the frame that follows them.
Future<void> settle(WidgetTester tester) async {
  await tester.pump();
  await tester.pump();
}

void main() {
  late FakeCallBackend backend;
  late CallCoordinator calls;

  setUp(() {
    backend = FakeCallBackend();
    calls = CallCoordinator(backend);
  });
  tearDown(() => calls.dispose());

  Future<void> show(WidgetTester tester, {String room = '!a:test'}) async {
    await tester.pumpWidget(
      BloatApplication(
        theme: bloatTheme(Brightness.dark),
        home: CupertinoPageScaffold(
          child: Column(
            children: [
              Row(
                children: [CallButton(calls: calls, roomId: room)],
              ),
              CallBar(calls: calls, roomId: room),
            ],
          ),
        ),
      ),
    );
    await settle(tester);
  }

  genericTestWidgets('the mobile header button joins and then leaves', (
    tester,
  ) async {
    await tester.pumpWidget(
      BloatApplication(
        theme: bloatTheme(Brightness.dark),
        home: CupertinoPageScaffold(
          child: Center(
            child: MobileCallButton(calls: calls, roomId: '!a:test'),
          ),
        ),
      ),
    );
    await settle(tester);
    final button = find.byKey(const ValueKey('mobile-conversation-call'));
    expect(find.bySemanticsLabel('Join call'), findsOneWidget);
    await tester.tap(button);
    await settle(tester);
    expect(backend.joins, ['!a:test']);
    expect(find.bySemanticsLabel('Leave call'), findsOneWidget);
    await tester.tap(button);
    await settle(tester);
    expect(backend.calls.single.leaves, 1);
    expect(find.bySemanticsLabel('Join call'), findsOneWidget);
  });

  genericTestWidgets('a room nobody is calling shows no bar', (tester) async {
    await show(tester);
    expect(find.byKey(const ValueKey('conversation-call-bar')), findsNothing);
    expect(findGlassTooltip('Join call'), findsOneWidget);
  });

  testWidgets('iOS offers only supported local call controls', (tester) async {
    await show(tester);
    await calls.join('!a:test');
    final call = backend.calls.single;
    call.controller.add(connected());
    await settle(tester);
    expect(
      find.byKey(const ValueKey('conversation-call-screen')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey('conversation-call-camera')),
      findsNothing,
    );
    final mute = find.byKey(const ValueKey('conversation-call-microphone'));
    final leave = find.byKey(const ValueKey('conversation-call-leave'));
    for (final button in [mute, leave]) {
      expect(tester.getSize(button).shortestSide, greaterThanOrEqualTo(44));
      await tester.tap(button);
      await settle(tester);
    }
    expect(call.microphone, [false]);
    expect(call.leaves, 1);
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  genericTestWidgets('others in the call are shown with a way to join', (
    tester,
  ) async {
    await show(tester);
    backend.rooms['!a:test']!.add(['@b:test', '@c:test']);
    await settle(tester);
    expect(find.text('2 people in the call'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('conversation-call-join')));
    await settle(tester);
    expect(backend.joins, ['!a:test']);
    expect(find.text('Joining the call…'), findsOneWidget);
  });

  genericTestWidgets('devices that cannot join see the call without Join', (
    tester,
  ) async {
    backend.canJoin = false;
    await show(tester);
    backend.rooms['!a:test']!.add(['@b:test']);
    await settle(tester);
    expect(find.text('1 person in the call'), findsOneWidget);
    expect(find.byKey(const ValueKey('conversation-call-join')), findsNothing);
  });

  genericTestWidgets(
    'a joined call shows who is speaking and muted, and leaves',
    (tester) async {
      await show(tester);
      await tester.tap(findGlassTooltip('Join call'));
      await settle(tester);
      final call = backend.calls.single;
      call.controller.add(
        connected(
          speaking: true,
          participants: const [
            CallParticipantView(
              userId: '@b:test',
              deviceId: 'B',
              connected: true,
              speaking: false,
              microphone: false,
            ),
          ],
        ),
      );
      await settle(tester);
      expect(find.text('You'), findsOneWidget);
      expect(find.text('@b:test'), findsOneWidget);
      expect(find.bySemanticsLabel('You, speaking'), findsOneWidget);
      expect(find.bySemanticsLabel('@b:test, microphone off'), findsOneWidget);

      await tester.tap(
        find.byKey(const ValueKey('conversation-call-microphone')),
      );
      await settle(tester);
      expect(call.microphone, [false]);

      expect(findGlassTooltip('Leave call'), findsNWidgets(2));
      await tester.tap(find.byKey(const ValueKey('conversation-call-leave')));
      await settle(tester);
      expect(call.leaves, 1);
      expect(findGlassTooltip('Join call'), findsOneWidget);
    },
  );

  genericTestWidgets(
    'a failed join is shown in its room and can be dismissed',
    (tester) async {
      backend.joinFailure = const ChatFailure(
        'Calls are only available in encrypted rooms for now.',
      );
      await show(tester);
      await tester.tap(findGlassTooltip('Join call'));
      await settle(tester);
      expect(
        find.text('Calls are only available in encrypted rooms for now.'),
        findsOneWidget,
      );
      await tester.tap(findGlassTooltip('Dismiss'));
      await settle(tester);
      expect(find.byKey(const ValueKey('conversation-call-bar')), findsNothing);
    },
  );

  genericTestWidgets('rooms without encryption show calls without Join', (
    tester,
  ) async {
    await tester.pumpWidget(
      BloatApplication(
        theme: bloatTheme(Brightness.dark),
        home: CupertinoPageScaffold(
          child: CallBar(calls: calls, roomId: '!a:test', joinable: false),
        ),
      ),
    );
    await settle(tester);
    backend.rooms['!a:test']!.add(['@b:test']);
    await settle(tester);
    expect(find.text('1 person in the call'), findsOneWidget);
    expect(find.byKey(const ValueKey('conversation-call-join')), findsNothing);
  });

  genericTestWidgets('after a failure the call is looked up again', (
    tester,
  ) async {
    await show(tester);
    final room = backend.rooms['!a:test']!;
    room.add(['@b:test']);
    await settle(tester);
    expect(find.text('1 person in the call'), findsOneWidget);
    room.addError(const ChatFailure('Could not read who is in the call.'));
    await settle(tester);
    expect(find.text('1 person in the call'), findsNothing);
    await tester.pump(const Duration(seconds: 5));
    expect(room.hasListener, isTrue);
    room.add(['@b:test', '@c:test']);
    await settle(tester);
    expect(find.text('2 people in the call'), findsOneWidget);
  });

  genericTestWidgets(
    'reconnecting allows stopping capture but not starting it',
    (tester) async {
      await show(tester);
      await calls.join('!a:test');
      final call = backend.calls.single;
      final screen = find.byKey(const ValueKey('conversation-call-screen'));
      final camera = find.byKey(const ValueKey('conversation-call-camera'));
      for (final sending in [false, true]) {
        call.controller.add(
          CallSnapshot(
            connection: CallConnection.reconnecting,
            microphone: true,
            speaking: false,
            participants: const [],
            camera: sending,
            screen: sending ? CallScreenShare.sharing : CallScreenShare.off,
          ),
        );
        await settle(tester);
        await tester.tap(screen);
        await tester.tap(camera);
        await settle(tester);
        expect(call.screen, sending ? ['stop'] : isEmpty);
        expect(call.camera, sending ? [false] : isEmpty);
      }
    },
  );

  genericTestWidgets('a call in another room is not shown here', (
    tester,
  ) async {
    await calls.join('!other:test');
    await show(tester);
    expect(find.text('You'), findsNothing);
    expect(findGlassTooltip('Join call'), findsOneWidget);
  });
}
