import 'dart:async';

import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/media_backend.dart';
import 'package:bloat/features/composer/message_composer.dart';
import 'package:bloat/platform/desktop_services.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'chat_controller_test.dart' show firstRoom;
import 'message_actions_controller_test.dart' show ActionBackend, actionMessage;
import 'support/glass_finders.dart';

class _MediaBackend extends ActionBackend implements MediaBackend {
  final sent = <String>[];

  @override
  Future<void> sendAttachment(
    String room,
    String name,
    String mime,
    Uint8List bytes, {
    String? caption,
  }) async => sent.add(name);

  @override
  Future<Uint8List> downloadAttachment(String room, String id) async =>
      Uint8List(1);
}

class _Desktop extends DesktopServices {
  int pasteRequests = 0;

  // Exercise the real typed adapter independently of app platform selection.
  @override
  bool get available => true;
  @override
  bool get filesAvailable => true;

  @override
  Stream<DesktopEvent> get events => const Stream.empty();

  @override
  Future<List<DesktopFile>> pickAttachments({
    bool paste = false,
    int? viewId,
    ValueChanged<String>? onPasteText,
  }) {
    if (paste) pasteRequests++;
    return super.pickAttachments(
      paste: paste,
      viewId: viewId,
      onPasteText: onPasteText,
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const methods = MethodChannel('dev.slopbot.desktop_services/methods');
  const clipboardText = 'Plain clipboard text';
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late _MediaBackend backend;
  late _Desktop desktop;
  int clipboardReads = 0;
  int nativePastes = 0;
  final pasteArguments = <Object?>[];
  Future<Object?> Function()? nativePaste;
  Future<Object?> Function()? nativePick;

  setUp(() {
    backend = _MediaBackend();
    desktop = _Desktop();
    clipboardReads = 0;
    nativePastes = 0;
    pasteArguments.clear();
    nativePaste = () async => const [];
    nativePick = () async => const [];
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.getData') {
        clipboardReads++;
        return {'text': clipboardText};
      }
      return null;
    });
    messenger.setMockMethodCallHandler(methods, (call) async {
      if (call.method == 'files.paste') {
        nativePastes++;
        pasteArguments.add(call.arguments);
        return nativePaste!();
      }
      if (call.method == 'files.pick') return nativePick!();
      // The composer is spell checked on macOS; nothing here is misspelled.
      if (call.method == 'spelling.check') return const <int>[];
      return null;
    });
  });

  tearDown(() {
    messenger.setMockMethodCallHandler(methods, null);
    messenger.setMockMethodCallHandler(SystemChannels.platform, null);
    debugDefaultTargetPlatformOverride = null;
  });

  final input = find.byKey(const ValueKey('message-input'));
  String text(WidgetTester tester) =>
      tester.widget<BloatTextField>(input).controller!.text;

  Future<void> open(WidgetTester tester, {String initial = ''}) async {
    final controller = ChatController(backend)..start();
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(controller.dispose);
    });
    await tester.pumpWidget(
      BloatApplication(
        home: CupertinoPageScaffold(
          child: MessageComposer(
            controller: controller,
            room: firstRoom,
            desktop: desktop,
          ),
        ),
      ),
    );
    if (initial.isNotEmpty) await tester.enterText(input, initial);
    await tester.tap(input);
    await tester.pumpAndSettle();
    clipboardReads = 0;
  }

  Future<void> paste(WidgetTester tester) async {
    final primary = defaultTargetPlatform == TargetPlatform.macOS
        ? LogicalKeyboardKey.metaLeft
        : LogicalKeyboardKey.controlLeft;
    await tester.sendKeyDownEvent(primary);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
    await tester.sendKeyUpEvent(primary);
    await tester.pumpAndSettle();
  }

  for (final platform in [
    TargetPlatform.linux,
    TargetPlatform.windows,
    TargetPlatform.macOS,
  ]) {
    testWidgets(
      '${platform.name} unsupported attachment paste preserves text paste',
      (tester) async {
        nativePaste = () async => throw PlatformException(
          code: 'unsupported',
          message: 'Native clipboard files are unsupported.',
        );
        await open(tester);
        await paste(tester);
        expect(desktop.pasteRequests, 1);
        expect(nativePastes, 1);
        expect(clipboardReads, greaterThan(0));
        expect(text(tester), clipboardText);
        expect(find.text('Could not paste the attachment.'), findsNothing);
        expect(find.byKey(const ValueKey('staged-files')), findsNothing);
        expect(backend.sent, isEmpty);
      },
      variant: TargetPlatformVariant.only(platform),
    );
  }

  testWidgets('a missing native paste implementation preserves text paste', (
    tester,
  ) async {
    nativePaste = () async => throw MissingPluginException();
    await open(tester);
    await paste(tester);
    expect(nativePastes, 1);
    expect(clipboardReads, greaterThan(0));
    expect(text(tester), clipboardText);
    expect(find.text('Could not paste the attachment.'), findsNothing);
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets(
    'an empty native file selection still invokes normal text paste',
    (tester) async {
      await open(tester);
      await paste(tester);
      expect(nativePastes, 1);
      expect(clipboardReads, greaterThan(0));
      expect(text(tester), clipboardText);
      expect(find.text('Could not paste the attachment.'), findsNothing);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
  );

  testWidgets(
    'a Linux clipboard link replaces the selection once without staging a file',
    (tester) async {
      const link = 'HTTPS://example.invalid/Page';
      nativePaste = () async => link;
      await open(tester, initial: 'before old after');
      final controller = tester.widget<BloatTextField>(input).controller!;
      controller.selection = const TextSelection(
        baseOffset: 7,
        extentOffset: 10,
      );
      await paste(tester);
      expect(nativePastes, 1);
      // Without this request the plugin returns no link text.
      expect(pasteArguments, [
        {'includeText': true},
      ]);
      expect(clipboardReads, 0);
      expect(text(tester), 'before $link after');
      expect(controller.selection.extentOffset, 7 + link.length);
      expect(find.byKey(const ValueKey('staged-files')), findsNothing);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.linux),
  );

  for (final code in ['failed', 'denied', 'cancelled', 'invalidInput']) {
    testWidgets(
      '$code attachment paste remains an error without text fallback',
      (tester) async {
        nativePaste = () async => throw PlatformException(
          code: code,
          message: 'File operation failed.',
        );
        await open(tester, initial: 'Keep this draft');
        await paste(tester);
        expect(nativePastes, 1);
        expect(clipboardReads, 0);
        expect(text(tester), 'Keep this draft');
        // The native reason replaces the generic notice.
        expect(find.text('File operation failed.'), findsOneWidget);
        expect(find.byKey(const ValueKey('staged-files')), findsNothing);
      },
      variant: TargetPlatformVariant.only(TargetPlatform.windows),
    );
  }

  // The native layers explain why they refused a selection or a clipboard.
  const refusal = 'Choose at most four files.';
  testWidgets('a refused paste shortcut shows the native reason', (
    tester,
  ) async {
    nativePaste = () async =>
        throw PlatformException(code: 'invalidInput', message: refusal);
    await open(tester);
    await paste(tester);
    expect(nativePastes, 1);
    expect(find.text(refusal), findsOneWidget);
    expect(find.text('Could not paste the attachment.'), findsNothing);
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('a refused Shift-paste shows the native reason', (tester) async {
    nativePaste = () async =>
        throw PlatformException(code: 'invalidInput', message: refusal);
    await open(tester);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();
    expect(nativePastes, 1);
    expect(find.text(refusal), findsOneWidget);
    expect(
      find.text('Could not open the attachment. Select the file again.'),
      findsNothing,
    );
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('a refused file picker selection shows the native reason', (
    tester,
  ) async {
    nativePick = () async =>
        throw PlatformException(code: 'invalidInput', message: refusal);
    await open(tester);
    await tester.tap(findGlassTooltip('Attach files'));
    await tester.pumpAndSettle();
    expect(find.text(refusal), findsOneWidget);
    expect(
      find.text('Could not open the attachment. Select the file again.'),
      findsNothing,
    );
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets(
    'invalid native file data does not silently paste clipboard text',
    (tester) async {
      nativePaste = () async => [
        {'name': 'broken.txt', 'mime': 'text/plain', 'bytes': Uint8List(0)},
      ];
      await open(tester);
      await paste(tester);
      expect(nativePastes, 1);
      expect(clipboardReads, 0);
      expect(text(tester), isEmpty);
      expect(find.text('Invalid or oversized file payload.'), findsOneWidget);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
  );

  testWidgets(
    'supported file paste stages the attachment without pasting text',
    (tester) async {
      nativePaste = () async => [
        {'name': 'Clipboard.txt', 'mime': 'text/plain', 'bytes': Uint8List(1)},
      ];
      await open(tester);
      await paste(tester);
      expect(nativePastes, 1);
      expect(clipboardReads, 0);
      expect(text(tester), isEmpty);
      expect(find.text('Clipboard.txt'), findsOneWidget);
      expect(find.byKey(const ValueKey('staged-files')), findsOneWidget);
      expect(find.text('Could not paste the attachment.'), findsNothing);
      expect(backend.sent, isEmpty);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
  );

  testWidgets(
    'a copied picture with text in ordinary compose pastes the text',
    (tester) async {
      nativePaste = () async => [
        {
          'name': 'Preview.png',
          'mime': 'image/png',
          'bytes': Uint8List(1),
          'clipboardImage': true,
        },
      ];
      await open(tester);
      await paste(tester);
      expect(text(tester), clipboardText);
      expect(find.byKey(const ValueKey('staged-files')), findsNothing);
    },
    variant: TargetPlatformVariant({
      TargetPlatform.macOS,
      TargetPlatform.linux,
      TargetPlatform.windows,
    }),
  );

  testWidgets(
    'an image file copied in a file manager attaches instead of its name',
    (tester) async {
      // Finder and file managers also publish the copied file's name as text.
      nativePaste = () async => [
        {'name': 'photo.jpg', 'mime': 'image/jpeg', 'bytes': Uint8List(1)},
      ];
      await open(tester);
      await paste(tester);
      expect(clipboardReads, 0);
      expect(text(tester), isEmpty);
      expect(find.text('photo.jpg'), findsOneWidget);
      expect(find.byKey(const ValueKey('staged-files')), findsOneWidget);
    },
    variant: TargetPlatformVariant({
      TargetPlatform.macOS,
      TargetPlatform.linux,
      TargetPlatform.windows,
    }),
  );

  testWidgets('an unavailable text flavor still stages the clipboard image', (
    tester,
  ) async {
    nativePaste = () async => [
      {
        'name': 'Preview.png',
        'mime': 'image/png',
        'bytes': Uint8List(1),
        'clipboardImage': true,
      },
    ];
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.getData') {
        throw PlatformException(code: 'unavailable');
      }
      return null;
    });
    await open(tester);
    await paste(tester);
    expect(find.text('Preview.png'), findsOneWidget);
    expect(text(tester), isEmpty);
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  for (final edit in [false, true]) {
    testWidgets(
      'a mixed clipboard pastes text into an active ${edit ? "edit" : "reply"}',
      (tester) async {
        nativePaste = () async => [
          {
            'name': 'Preview.png',
            'mime': 'image/png',
            'bytes': Uint8List(1),
            'clipboardImage': true,
          },
        ];
        await open(tester);
        final controller = tester
            .widget<MessageComposer>(find.byType(MessageComposer))
            .controller;
        final target = actionMessage('source');
        if (edit) {
          controller.beginEdit(firstRoom.id, target);
        } else {
          controller.beginReply(firstRoom.id, target);
        }
        await tester.pump();
        await tester.enterText(input, '');
        await paste(tester);
        expect(text(tester), clipboardText);
        expect(find.byKey(const ValueKey('staged-files')), findsNothing);
        expect(controller.compositionFor(firstRoom.id)?.target.id, 'source');
      },
      variant: TargetPlatformVariant.only(TargetPlatform.macOS),
    );
  }

  for (final edit in [false, true]) {
    testWidgets(
      'Shift-paste during an ${edit ? "edit" : "reply"} explains why nothing attaches',
      (tester) async {
        nativePaste = () async => [
          {'name': 'photo.jpg', 'mime': 'image/jpeg', 'bytes': Uint8List(1)},
        ];
        await open(tester);
        final controller = tester
            .widget<MessageComposer>(find.byType(MessageComposer))
            .controller;
        final target = actionMessage('source');
        if (edit) {
          controller.beginEdit(firstRoom.id, target);
        } else {
          controller.beginReply(firstRoom.id, target);
        }
        await tester.pump();
        await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
        await tester.pumpAndSettle();
        expect(nativePastes, 1);
        expect(find.byKey(const ValueKey('staged-files')), findsNothing);
        expect(
          find.text(
            'Finish or cancel the reply or edit before attaching files.',
          ),
          findsOneWidget,
        );
        expect(controller.compositionFor(firstRoom.id)?.target.id, 'source');
      },
      variant: TargetPlatformVariant.only(TargetPlatform.macOS),
    );
  }

  testWidgets(
    'unsupported paste completion after disposal does not read text',
    (tester) async {
      final gate = Completer<Object?>();
      nativePaste = () => gate.future;
      await open(tester);
      await paste(tester);
      expect(nativePastes, 1);
      await tester.pumpWidget(const SizedBox.shrink());
      gate.completeError(PlatformException(code: 'unsupported'));
      await tester.pumpAndSettle();
      expect(clipboardReads, 0);
      expect(tester.takeException(), isNull);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
  );

  test(
    'adapter retains unsupported file errors for paste and picker',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      messenger.setMockMethodCallHandler(
        methods,
        (_) async => throw PlatformException(
          code: 'unsupported',
          message: 'Files are unavailable.',
        ),
      );
      for (final paste in [false, true]) {
        await expectLater(
          desktop.pickAttachments(paste: paste),
          throwsA(
            isA<PlatformException>()
                .having((error) => error.code, 'code', 'unsupported')
                .having(
                  (error) => error.message,
                  'message',
                  'Files are unavailable.',
                ),
          ),
        );
      }
    },
  );
}
