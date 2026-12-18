import 'dart:async';

import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/app/glass_widgets.dart';
import 'package:bloat/core/call_backend.dart';
import 'package:bloat/core/call_coordinator.dart';
import 'package:bloat/features/calls/call_video.dart';
import 'package:flutter_test/flutter_test.dart';

import 'call_bar_test.dart' show settle;
import 'call_coordinator_test.dart' show FakeCallBackend, connected;
import 'support/generic_platform.dart';

class FakeVideoTexture implements CallVideoTexture {
  FakeVideoTexture(this.textureId, this.log, this.read);
  final Completer<bool> read;

  @override
  Future<bool> waitForFirstRead() => read.future;
  @override
  final int textureId;
  final List<String> log;

  @override
  int get sinkAddress => textureId * 8;

  @override
  Future<void> dispose() async => log.add('dispose $textureId');
}

class FakeVideoTextures implements CallVideoTextures {
  bool available = true;
  final log = <String>[];
  int _next = 1;
  final reads = <Completer<bool>>[];

  @override
  bool get supported => available;

  @override
  Future<CallVideoTexture> create() async {
    final id = _next++;
    log.add('create $id');
    final read = Completer<bool>();
    reads.add(read);
    return FakeVideoTexture(id, log, read);
  }
}

const bob = CallParticipantView(
  userId: '@b:test',
  deviceId: 'B',
  connected: true,
  speaking: false,
  microphone: true,
  camera: true,
);

void main() {
  late FakeCallBackend backend;
  late CallCoordinator calls;
  late FakeVideoTextures textures;

  setUp(() {
    backend = FakeCallBackend();
    calls = CallCoordinator(backend);
    textures = FakeVideoTextures();
  });
  tearDown(() => calls.dispose());

  Future<void> show(WidgetTester tester) async {
    await tester.pumpWidget(
      BloatApplication(
        theme: bloatTheme(Brightness.dark),
        home: CupertinoPageScaffold(
          child: Column(
            children: [
              CallStage(calls: calls, roomId: '!a:test', textures: textures),
            ],
          ),
        ),
      ),
    );
    await settle(tester);
  }

  Finder stage() => find.byKey(const ValueKey('conversation-call-stage'));

  genericTestWidgets('no stage without cameras', (tester) async {
    await show(tester);
    expect(stage(), findsNothing);
    await calls.join('!a:test');
    backend.calls.single.controller.add(
      connected(
        participants: [
          const CallParticipantView(
            userId: '@b:test',
            deviceId: 'B',
            connected: true,
            speaking: false,
            microphone: true,
          ),
        ],
      ),
    );
    await settle(tester);
    expect(stage(), findsNothing);
    expect(textures.log, isEmpty);
  });

  genericTestWidgets('a camera shows in a texture once its size is known', (
    tester,
  ) async {
    await show(tester);
    await calls.join('!a:test');
    final call = backend.calls.single;
    call.controller.add(connected(participants: [bob]));
    await settle(tester);
    expect(stage(), findsOneWidget);
    expect(find.bySemanticsLabel('@b:test, camera'), findsOneWidget);
    expect(textures.log, ['create 1']);
    final shown = call.shown.single;
    expect((shown.user, shown.device, shown.sink), ('@b:test', 'B', 8));
    expect(find.byType(Texture), findsNothing, reason: 'no frame size yet');
    shown.sizes.add(const CallVideoSize(640, 360));
    await settle(tester);
    expect(tester.widget<Texture>(find.byType(Texture)).textureId, 1);

    // The camera goes off: the view cancels its video, and only then lets
    // the texture go.
    final cancelled = Completer<void>();
    shown.sizes.onCancel = () => cancelled.future;
    call.controller.add(connected(participants: [bob.copyWithCamera(false)]));
    await settle(tester);
    expect(stage(), findsNothing);
    expect(textures.log, ['create 1'], reason: 'still in use');
    cancelled.complete();
    await settle(tester);
    expect(textures.log, ['create 1', 'dispose 1']);
  });

  genericTestWidgets('a video that ends while shown is asked for again', (
    tester,
  ) async {
    await show(tester);
    await calls.join('!a:test');
    final call = backend.calls.single;
    call.controller.add(connected(participants: [bob]));
    await settle(tester);
    final first = call.shown.single;
    first.sizes.add(const CallVideoSize(640, 360));
    await settle(tester);
    // A reconnect gave the camera a new track: the old view ended.
    await first.sizes.close();
    await settle(tester);
    expect(call.shown, hasLength(1), reason: 'not at once');
    await tester.pump(const Duration(seconds: 1));
    expect(call.shown, hasLength(2));
    expect(call.shown.last.sink, first.sink, reason: 'the same texture');
    expect(textures.log, ['create 1']);
  });

  genericTestWidgets('this device sees its own camera mirrored', (
    tester,
  ) async {
    await show(tester);
    await calls.join('!a:test');
    final call = backend.calls.single;
    call.controller.add(
      const CallSnapshot(
        connection: CallConnection.connected,
        microphone: true,
        camera: true,
        speaking: true,
        participants: [],
      ),
    );
    await settle(tester);
    expect(find.bySemanticsLabel('You, camera, speaking'), findsOneWidget);
    final shown = call.shown.single;
    expect(shown.user, isNull, reason: 'the own camera');
    shown.sizes.add(const CallVideoSize(1280, 720));
    await settle(tester);
    final flip = tester.widget<Transform>(
      find.ancestor(of: find.byType(Texture), matching: find.byType(Transform)),
    );
    expect(flip.transform.entry(0, 0), -1, reason: 'mirrored');
  });

  genericTestWidgets('a previewed screen can be shared or cancelled', (
    tester,
  ) async {
    await show(tester);
    await calls.join('!a:test');
    final call = backend.calls.single;
    CallSnapshot sharing(CallScreenShare screen) => CallSnapshot(
      connection: CallConnection.connected,
      microphone: true,
      speaking: false,
      participants: const [],
      screen: screen,
    );
    call.controller.add(sharing(CallScreenShare.preview));
    await settle(tester);
    expect(
      find.bySemanticsLabel('Your screen, only you see this, screen'),
      findsOneWidget,
    );
    expect(call.shown.single.source, CallVideoSource.screen);
    final share = find.byKey(const ValueKey('call-screen-share'));
    expect(find.text('Preparing preview…'), findsOneWidget);
    expect(tester.widget<BloatTextButton>(share).onPressed, isNull);
    call.shown.single.sizes.add(const CallVideoSize(1280, 720));
    await settle(tester);
    expect(tester.widget<BloatTextButton>(share).onPressed, isNull);
    textures.reads.single.complete(true);
    await settle(tester);
    expect(find.text('Preparing preview…'), findsNothing);
    await tester.tap(share);
    await settle(tester);
    expect(call.screen, ['share']);
    call.controller.add(sharing(CallScreenShare.sharing));
    await settle(tester);
    expect(find.bySemanticsLabel('Your screen, screen'), findsOneWidget);
    expect(find.byKey(const ValueKey('call-screen-share')), findsNothing);
    call.controller.add(sharing(CallScreenShare.off));
    await settle(tester);
    expect(stage(), findsNothing);
  });

  genericTestWidgets(
    'a lost preview must be confirmed again and can always be cancelled',
    (tester) async {
      await show(tester);
      await calls.join('!a:test');
      final call = backend.calls.single;
      call.controller.add(
        const CallSnapshot(
          connection: CallConnection.connected,
          microphone: true,
          speaking: false,
          participants: [],
          screen: CallScreenShare.preview,
        ),
      );
      await settle(tester);
      final share = find.byKey(const ValueKey('call-screen-share'));
      call.shown.single.sizes.add(const CallVideoSize(1280, 720));
      textures.reads.single.complete(true);
      await settle(tester);
      expect(tester.widget<BloatTextButton>(share).onPressed, isNotNull);
      await call.shown.single.sizes.close();
      await settle(tester);
      expect(tester.widget<BloatTextButton>(share).onPressed, isNull);
      await tester.pump(const Duration(seconds: 1));
      await settle(tester);
      expect(textures.reads, hasLength(2));
      textures.reads.last.complete(false);
      await settle(tester);
      expect(find.text('Preview unavailable'), findsOneWidget);
      expect(tester.widget<BloatTextButton>(share).onPressed, isNull);
      await tester.tap(find.byKey(const ValueKey('call-screen-cancel')));
      await settle(tester);
      expect(call.screen, ['stop']);
    },
  );

  genericTestWidgets("others' screens show as tiles", (tester) async {
    await show(tester);
    await calls.join('!a:test');
    final call = backend.calls.single;
    call.controller.add(
      connected(
        participants: [
          const CallParticipantView(
            userId: '@b:test',
            deviceId: 'B',
            connected: true,
            speaking: false,
            microphone: true,
            screen: true,
          ),
        ],
      ),
    );
    await settle(tester);
    expect(find.bySemanticsLabel('@b:test, screen'), findsOneWidget);
    final shown = call.shown.single;
    expect((shown.user, shown.source), ('@b:test', CallVideoSource.screen));
  });

  genericTestWidgets('platforms without textures show no stage', (
    tester,
  ) async {
    textures.available = false;
    await show(tester);
    await calls.join('!a:test');
    backend.calls.single.controller.add(connected(participants: [bob]));
    await settle(tester);
    expect(stage(), findsNothing);
    expect(textures.log, isEmpty);
  });
}

extension on CallParticipantView {
  CallParticipantView copyWithCamera(bool camera) => CallParticipantView(
    userId: userId,
    deviceId: deviceId,
    connected: this.connected,
    speaking: speaking,
    microphone: microphone,
    camera: camera,
  );
}
