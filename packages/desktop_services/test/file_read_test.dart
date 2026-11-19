import 'package:desktop_services/desktop_services.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('dev.slopbot.desktop_services/methods');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  setUp(() => debugDefaultTargetPlatformOverride = TargetPlatform.macOS);
  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    messenger.setMockMethodCallHandler(channel, null);
  });
  test(
    'large selected files cross the channel only in bounded chunks',
    () async {
      const size = 20 * 1024 * 1024 + 17;
      var offset = 0, closed = false;
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'files.pick') {
          return [
            {
              'id': 'opaque',
              'name': 'large.mov',
              'mime': 'video/quicktime',
              'size': size,
            },
          ];
        }
        if (call.method == 'files.closeRead') {
          closed = true;
          return null;
        }
        expect(call.method, 'files.read');
        final arguments = call.arguments as Map;
        expect(arguments['id'], 'opaque');
        expect(arguments['offset'], offset);
        final length = arguments['length'] as int;
        expect(length, lessThanOrEqualTo(256 * 1024));
        offset += length;
        return Uint8List(length);
      });
      final file = (await const DesktopServices().files.pick()).single;
      expect(file.size, size);
      expect(file.isStreamed, isTrue);
      var received = 0;
      await for (final chunk in file.openRead()) {
        received += chunk.length;
      }
      expect(received, size);
      await file.close();
      expect(closed, isTrue);
    },
  );
  test(
    'premature native EOF reports source change instead of truncating',
    () async {
      messenger.setMockMethodCallHandler(
        channel,
        (call) async => call.method == 'files.pick'
            ? [
                {
                  'id': 'opaque',
                  'name': 'file.bin',
                  'mime': 'application/octet-stream',
                  'size': 12,
                },
              ]
            : Uint8List(0),
      );
      final file = (await const DesktopServices().files.pick()).single;
      await expectLater(
        file.openRead().drain<void>(),
        throwsA(isA<DesktopException>()),
      );
    },
  );
}
