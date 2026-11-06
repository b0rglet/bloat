import 'package:bloat/platform/quit_presentation.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('dev.slopbot.bloat/windowsStartup');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    messenger.setMockMethodCallHandler(channel, null);
  });
  test(
    'Windows quit coordinates activation without enabling fast quit',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      final calls = <String>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call.method);
        return null;
      });
      const presentation = QuitPresentation();
      expect(await presentation.isUserInitiated(), isFalse);
      await presentation.begin();
      await presentation.restore();
      await presentation.finish();
      expect(calls, ['begin', 'restore', 'finish']);
    },
  );
  test(
    'default Windows build tolerates the absent experimental channel',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      const presentation = QuitPresentation();
      await presentation.begin();
      await presentation.restore();
      await presentation.finish();
    },
  );
  test('other platforms do not invoke Windows startup', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    var calls = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls++;
      return null;
    });
    const presentation = QuitPresentation();
    await presentation.begin();
    await presentation.finish();
    expect(calls, 0);
  });
}
