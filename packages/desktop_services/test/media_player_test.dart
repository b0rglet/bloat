import 'dart:async';

import 'package:desktop_services/desktop_services.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final calls = <(int, MethodCall)>[];
  final channels = <MethodChannel>[];
  PlatformException? failure;

  setUp(() {
    failure = null;
    calls.clear();
    messenger.setMockMethodCallHandler(SystemChannels.platform_views, (
      call,
    ) async {
      if (call.method != 'create') return null;
      final args = call.arguments as Map;
      expect(args['viewType'], DesktopMediaPlayer.viewType);
      final id = args['id'] as int;
      final channel = MethodChannel('${DesktopMediaPlayer.viewType}/$id');
      channels.add(channel);
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add((id, call));
        if (call.method == 'load' && failure != null) throw failure!;
        return null;
      });
      return null;
    });
  });

  tearDown(() {
    messenger.setMockMethodCallHandler(SystemChannels.platform_views, null);
    for (final channel in channels) {
      messenger.setMockMethodCallHandler(channel, null);
    }
    channels.clear();
  });

  Widget player(
    Uint8List bytes, {
    String mime = 'audio/wav',
    ValueChanged<DesktopException>? onError,
  }) => Directionality(
    textDirection: TextDirection.ltr,
    child: SizedBox(
      width: 300,
      height: 80,
      child: DesktopMediaPlayer(bytes: bytes, mime: mime, onError: onError),
    ),
  );

  testWidgets(
    'replacement releases the previous native player and removal releases the next',
    (tester) async {
      final first = Uint8List.fromList([1, 2, 3]),
          second = Uint8List.fromList([4, 5, 6]);
      await tester.pumpWidget(player(first));
      await tester.pumpAndSettle();
      expect(calls.map((entry) => entry.$2.method), ['load']);
      final firstId = calls.single.$1;
      expect((calls.single.$2.arguments as Map)['bytes'], first);
      await tester.pumpWidget(player(second));
      await tester.pumpAndSettle();
      expect(
        calls
            .where((entry) => entry.$1 == firstId)
            .map((entry) => entry.$2.method),
        ['load', 'dispose'],
      );
      expect(calls.where((entry) => entry.$2.method == 'load'), hasLength(2));
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
      expect(
        calls.where((entry) => entry.$2.method == 'dispose'),
        hasLength(2),
      );
    },
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );

  testWidgets('native load and decoder failures reach the caller', (
    tester,
  ) async {
    final errors = <DesktopException>[];
    failure = PlatformException(
      code: 'invalidInput',
      message: 'Unsupported media format or size.',
    );
    await tester.pumpWidget(player(Uint8List(2), onError: errors.add));
    await tester.pumpAndSettle();
    expect(errors.single.code, DesktopErrorCode.invalidInput);
    final completed = Completer<void>();
    messenger.handlePlatformMessage(
      channels.single.name,
      const StandardMethodCodec().encodeMethodCall(const MethodCall('error')),
      (_) => completed.complete(),
    );
    await completed.future;
    expect(errors.last.code, DesktopErrorCode.failed);
    expect(errors.last.message, contains('macOS'));
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  testWidgets(
    'a retained hidden pane releases playback and reveal creates a paused player',
    (tester) async {
      final bytes = Uint8List.fromList([1, 2, 3]);
      Widget pane(bool visible) =>
          TickerMode(enabled: visible, child: player(bytes));
      await tester.pumpWidget(pane(true));
      await tester.pumpAndSettle();
      final firstId = calls.single.$1;
      await tester.pumpWidget(pane(false));
      await tester.pumpAndSettle();
      expect(find.byType(AppKitView), findsNothing);
      expect(
        calls
            .where((entry) => entry.$1 == firstId)
            .map((entry) => entry.$2.method),
        ['load', 'dispose'],
      );
      await tester.pumpWidget(pane(true));
      await tester.pumpAndSettle();
      expect(find.byType(AppKitView), findsOneWidget);
      final newCalls = calls.where((entry) => entry.$1 != firstId).toList();
      expect(newCalls.map((entry) => entry.$2.method), ['load']);
      expect((newCalls.single.$2.arguments as Map)['bytes'], bytes);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );

  testWidgets(
    'unsupported platforms never instantiate a player',
    (tester) async {
      await tester.pumpWidget(player(Uint8List(1)));
      await tester.pumpAndSettle();
      expect(
        find.text('Playback is unavailable for this attachment.'),
        findsOneWidget,
      );
      expect(calls, isEmpty);
      expect(DesktopMediaPlayer.supports('audio/wav'), isFalse);
    },
    variant: TargetPlatformVariant({
      TargetPlatform.windows,
      TargetPlatform.linux,
    }),
  );

  testWidgets('unknown types and excessive payloads remain inert on macOS', (
    tester,
  ) async {
    await tester.pumpWidget(
      player(Uint8List(1), mime: 'application/vnd.apple.mpegurl'),
    );
    await tester.pumpAndSettle();
    expect(calls, isEmpty);
    await tester.pumpWidget(player(Uint8List(DesktopMediaPlayer.maxBytes + 1)));
    await tester.pumpAndSettle();
    expect(calls, isEmpty);
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));
}
