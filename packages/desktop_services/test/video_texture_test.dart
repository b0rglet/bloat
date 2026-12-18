import 'package:desktop_services/desktop_services.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final calls = <MethodCall>[];
  Object? createReply;

  setUp(() {
    calls.clear();
    createReply = {'id': 7, 'sink': 4096};
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    messenger.setMockMethodCallHandler(DesktopVideoTexture.channel, (
      call,
    ) async {
      calls.add(call);
      if (call.method == 'create') return createReply;
      if (call.method == 'waitForFirstRead') return true;
      if (call.method == 'dispose') {
        if ((call.arguments as Map)['id'] != 7) {
          throw PlatformException(
            code: 'invalidInput',
            message: 'Unknown video texture.',
          );
        }
        return null;
      }
      throw MissingPluginException();
    });
  });

  tearDown(() {
    messenger.setMockMethodCallHandler(DesktopVideoTexture.channel, null);
    debugDefaultTargetPlatformOverride = null;
  });

  test('a texture has an ID and a sink address, and disposes once', () async {
    final texture = await DesktopVideoTexture.create();
    expect(texture.textureId, 7);
    expect(texture.sinkAddress, 4096);
    await texture.dispose();
    await texture.dispose();
    expect(calls.map((call) => call.method), ['create', 'dispose']);
    expect(calls.last.arguments, {'id': 7});
  });

  test(
    'read confirmation is scoped to a live texture and requested once',
    () async {
      final texture = await DesktopVideoTexture.create();
      expect(await texture.waitForFirstRead(), isTrue);
      expect(await texture.waitForFirstRead(), isTrue);
      expect(calls.last.arguments, {'id': 7});
      await texture.dispose();
      expect(await texture.waitForFirstRead(), isFalse);
      expect(calls.map((call) => call.method), [
        'create',
        'waitForFirstRead',
        'dispose',
      ]);
    },
  );

  test('a reply without a sink fails', () async {
    createReply = {'id': 7, 'sink': 0};
    await expectLater(
      DesktopVideoTexture.create(),
      throwsA(
        isA<DesktopException>().having(
          (error) => error.code,
          'code',
          DesktopErrorCode.failed,
        ),
      ),
    );
  });

  test('native errors keep their code', () async {
    messenger.setMockMethodCallHandler(DesktopVideoTexture.channel, (
      call,
    ) async {
      throw PlatformException(code: 'notReady', message: 'Detached.');
    });
    await expectLater(
      DesktopVideoTexture.create(),
      throwsA(
        isA<DesktopException>()
            .having((error) => error.code, 'code', DesktopErrorCode.notReady)
            .having((error) => error.message, 'message', 'Detached.'),
      ),
    );
  });

  test('iOS is supported too', () {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    expect(DesktopVideoTexture.supported, isTrue);
  });

  test('other platforms are unsupported', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    expect(DesktopVideoTexture.supported, isFalse);
    await expectLater(
      DesktopVideoTexture.create(),
      throwsA(
        isA<DesktopException>().having(
          (error) => error.code,
          'code',
          DesktopErrorCode.unsupported,
        ),
      ),
    );
    expect(calls, isEmpty);
  });
}
