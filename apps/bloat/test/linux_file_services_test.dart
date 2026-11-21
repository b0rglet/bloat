import 'dart:convert';

import 'package:bloat/app/glass_widgets.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/media_backend.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/features/composer/message_composer.dart';
import 'package:bloat/features/media/attachment_view.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'chat_controller_test.dart' show ControlledBackend, firstRoom;

class _Backend extends ControlledBackend implements MediaBackend {
  @override
  Future<Uint8List> downloadAttachment(String room, String event) async =>
      Uint8List(1);
  @override
  Future<void> sendAttachment(
    String room,
    String name,
    String mime,
    Uint8List bytes, {
    String? caption,
  }) async {}
}

const _image = Attachment(
  name: 'fixture.png',
  mime: 'image/png',
  size: 70,
  image: true,
  encrypted: true,
);

Finder _icon(String tooltip) => find.byWidgetPredicate(
  (widget) => widget is BloatIconButton && widget.tooltip == tooltip,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const methods = MethodChannel('dev.slopbot.desktop_services/methods');
  const events = MethodChannel('dev.slopbot.desktop_services/events');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final calls = <String>[];
  Future<Object?> Function(MethodCall)? reply;
  setUp(() {
    calls.clear();
    reply = null;
    messenger.setMockMethodCallHandler(methods, (call) async {
      calls.add(call.method);
      if (reply case final handle?) return handle(call);
      throw PlatformException(
        code: 'unsupported',
        message: 'Synthetic file service unavailable.',
      );
    });
    messenger.setMockMethodCallHandler(events, (call) async {
      calls.add('events.${call.method}');
      return null;
    });
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.getData') {
        return {'text': 'Plain Linux paste'};
      }
      return null;
    });
  });
  tearDown(() {
    messenger.setMockMethodCallHandler(methods, null);
    messenger.setMockMethodCallHandler(events, null);
    messenger.setMockMethodCallHandler(SystemChannels.platform, null);
  });

  Future<void> composer(WidgetTester tester) async {
    final controller = ChatController(_Backend())..start();
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      await controller.dispose();
    });
    await tester.pumpWidget(
      BloatApplication(
        home: CupertinoPageScaffold(
          child: MessageComposer(controller: controller, room: firstRoom),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets(
    'Linux offers Attach and pastes text when the clipboard has no files',
    (tester) async {
      reply = (call) async => call.method == 'files.paste' ? [] : null;
      await composer(tester);
      expect(_icon('Attach files'), findsOneWidget);
      final input = find.byKey(const ValueKey('message-input'));
      await tester.tap(input);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();
      expect(
        tester.widget<BloatTextField>(input).controller!.text,
        'Plain Linux paste',
      );
      expect(calls, contains('files.paste'));
      expect(find.byKey(const ValueKey('staged-files')), findsNothing);
      expect(find.textContaining('16 MiB'), findsNothing);
      expect(tester.takeException(), isNull);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.linux),
  );

  for (final sidebar in [false, true]) {
    testWidgets(
      'Linux ${sidebar ? 'sidebar' : 'timeline'} saves through the native dialog and loads image previews',
      (tester) async {
        var loads = 0;
        final bytes = base64Decode(
          'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGNgZGL+DwABFAEG1rmmRQAAAABJRU5ErkJggg==',
        );
        Future<Uint8List> load() async {
          loads++;
          return bytes;
        }

        await tester.pumpWidget(
          BloatApplication(
            home: CupertinoPageScaffold(
              child: SizedBox(
                width: 300,
                child: sidebar
                    ? AttachmentView.sidebar(
                        attachment: _image,
                        autoPreview: false,
                        status: SendStatus.sent,
                        load: load,
                        attribution: 'Alice',
                      )
                    : AttachmentView(
                        attachment: _image,
                        autoPreview: false,
                        status: SendStatus.sent,
                        load: load,
                      ),
              ),
            ),
          ),
        );
        expect(loads, 0);
        expect(
          _icon('Saving attachments is unavailable on this platform.'),
          findsNothing,
        );
        if (!sidebar) {
          final save = find.ancestor(
            of: find.text('Save…'),
            matching: find.byType(BloatTextButton),
          );
          expect(tester.widget<BloatTextButton>(save).onPressed, isNotNull);
        }
        await tester.tap(
          sidebar ? _icon('Load preview') : find.text('Load preview'),
        );
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 100)),
        );
        await tester.pumpAndSettle();
        expect(loads, 1);
        expect(find.byType(Image), findsOneWidget);
        expect(calls, isEmpty);
        expect(tester.takeException(), isNull);
      },
      variant: TargetPlatformVariant.only(TargetPlatform.linux),
    );
  }

  for (final platform in [
    TargetPlatform.macOS,
    TargetPlatform.windows,
    TargetPlatform.linux,
  ]) {
    testWidgets(
      '${platform.name} unavailable picker is not misreported as a file-size error',
      (tester) async {
        await composer(tester);
        await tester.tap(_icon('Attach files'));
        await tester.pumpAndSettle();
        expect(
          find.text('File attachments are unavailable on this platform.'),
          findsOneWidget,
        );
        expect(find.textContaining('16 MiB'), findsNothing);
        expect(calls, contains('files.pick'));
        expect(tester.takeException(), isNull);
      },
      variant: TargetPlatformVariant.only(platform),
    );

    testWidgets(
      '${platform.name} unavailable Save is not misreported as a preview limit',
      (tester) async {
        await tester.pumpWidget(
          BloatApplication(
            home: AttachmentView(
              attachment: _image,
              autoPreview: false,
              status: SendStatus.sent,
              load: () async => Uint8List(1),
            ),
          ),
        );
        await tester.tap(find.text('Save…'));
        await tester.pumpAndSettle();
        expect(
          find.text('Saving attachments is unavailable on this platform.'),
          findsOneWidget,
        );
        expect(find.textContaining('preview limits'), findsNothing);
        expect(calls, ['files.save']);
        expect(tester.takeException(), isNull);
      },
      variant: TargetPlatformVariant.only(platform),
    );
  }
}
