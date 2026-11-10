import 'package:bloat/platform/quit_presentation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  for (final platform in [TargetPlatform.macOS, TargetPlatform.linux]) {
    testWidgets('$platform native quit intent and reopen use the same owner', (
      tester,
    ) async {
      const channel = MethodChannel('dev.slopbot.bloat/quit');
      final calls = <String>[];
      var userInitiated = false;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
        call,
      ) async {
        calls.add(call.method);
        return call.method == 'userInitiated' ? userInitiated : null;
      });
      const presentation = QuitPresentation();
      var reopened = 0;
      presentation.attach(() => reopened++);
      addTearDown(() {
        presentation.dispose();
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          channel,
          null,
        );
      });

      expect(await presentation.isUserInitiated(), isFalse);
      userInitiated = true;
      expect(await presentation.isUserInitiated(), isTrue);
      await presentation.begin();
      await presentation.restore();
      await presentation.finish();
      expect(calls, [
        'userInitiated',
        'userInitiated',
        'begin',
        'restore',
        'finish',
      ]);
      await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
        channel.name,
        const StandardMethodCodec().encodeMethodCall(
          const MethodCall('reopen'),
        ),
        (_) {},
      );
      expect(reopened, 1);
    }, variant: TargetPlatformVariant({platform}));
  }
}
