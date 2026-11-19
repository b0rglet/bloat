import 'dart:async';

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
    'export serializes bounded writes and commits only after the final write',
    () async {
      final calls = <MethodCall>[];
      final writing = Completer<void>();
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        if (call.method == 'files.beginSave') return 'opaque';
        if (call.method == 'files.writeSave' && calls.length == 2) {
          await writing.future;
        }
        return null;
      });
      final save = (await const DesktopServices(viewId: 42).files
          .beginSave('history.json'))!;
      final first = save.write(Uint8List.fromList([1]));
      final second = save.write(Uint8List.fromList([2]));
      final commit = save.commit();
      await Future<void>.delayed(Duration.zero);
      expect(calls.map((call) => call.method), [
        'files.beginSave',
        'files.writeSave',
      ]);
      writing.complete();
      await Future.wait([first, second, commit]);
      expect(calls.map((call) => call.method), [
        'files.beginSave',
        'files.writeSave',
        'files.writeSave',
        'files.commitSave',
      ]);
      expect(
        calls.every((call) => (call.arguments as Map)['viewId'] == 42),
        isTrue,
      );
      await expectLater(
        save.write(Uint8List(1)),
        throwsA(isA<DesktopException>()),
      );
    },
  );

  test(
    'a failed write cannot publish a partial export and can still cancel',
    () async {
      final calls = <String>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call.method);
        if (call.method == 'files.beginSave') return 'opaque';
        if (call.method == 'files.writeSave') {
          throw PlatformException(code: 'failed');
        }
        return null;
      });
      final save = (await const DesktopServices().files.beginSave(
        'history.json',
      ))!;
      await expectLater(
        save.write(Uint8List(1)),
        throwsA(isA<DesktopException>()),
      );
      await expectLater(save.commit(), throwsA(isA<DesktopException>()));
      await save.cancel();
      expect(calls, ['files.beginSave', 'files.writeSave', 'files.cancelSave']);
    },
  );

  test(
    'a Windows commit cancelled during quit fails and still releases its stage',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      final calls = <String>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call.method);
        if (call.method == 'files.beginSave') return 'opaque';
        if (call.method == 'files.commitSave') {
          throw PlatformException(code: 'cancelled');
        }
        return null;
      });
      final save = (await const DesktopServices().files.beginSave(
        'history.json',
      ))!;
      await save.write(Uint8List.fromList([1, 2, 3]));
      await expectLater(
        save.commit(),
        throwsA(
          isA<DesktopException>().having(
            (error) => error.code,
            'code',
            DesktopErrorCode.cancelled,
          ),
        ),
      );
      await save.cancel();
      expect(calls, [
        'files.beginSave',
        'files.writeSave',
        'files.commitSave',
        'files.cancelSave',
      ]);
    },
  );

  test(
    'cancelled selection returns null, oversized chunks never cross channel',
    () async {
      var selected = false;
      final calls = <String>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call.method);
        return selected ? 'opaque' : null;
      });
      expect(
        await const DesktopServices().files.beginSave('history.json'),
        isNull,
      );
      selected = true;
      final save = (await const DesktopServices().files.beginSave(
        'history.json',
      ))!;
      await expectLater(
        save.write(Uint8List(DesktopFileSave.maximumChunkBytes + 1)),
        throwsA(isA<DesktopException>()),
      );
      expect(calls, ['files.beginSave', 'files.beginSave']);
    },
  );
}
