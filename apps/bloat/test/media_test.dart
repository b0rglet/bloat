import 'support/glass_finders.dart';

import 'package:bloat/app/glass_widgets.dart';
import 'package:bloat/core/appearance.dart';

import 'dart:async';
import 'dart:convert';

import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/media_backend.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/features/composer/message_composer.dart';
import 'package:bloat/features/media/attachment_view.dart';
import 'package:bloat/platform/desktop_services.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:flutter/services.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:bloat/core/chat_backend.dart';
import 'package:bloat/core/thread_backend.dart';

import 'concurrent_threads_test.dart' show PaneBackend;
import 'thread_panes_test.dart' show settleController;

import 'chat_controller_test.dart' show ControlledBackend, firstRoom;
import 'support/generic_platform.dart';

class _MediaBackend extends ControlledBackend implements MediaBackend {
  final sent = <String>[];
  final captions = <String?>[];
  bool fail = false;
  String? failName;
  Completer<void>? uploadGate;
  @override
  Future<void> sendAttachment(
    String roomId,
    String name,
    String mime,
    Uint8List bytes, {
    String? caption,
  }) async {
    await uploadGate?.future;
    if (fail || name == failName) {
      throw const ChatFailure('Could not save upload.');
    }
    sent.add(name);
    captions.add(caption);
  }

  @override
  Future<Uint8List> downloadAttachment(String roomId, String id) async =>
      Uint8List(1);
}

class _Desktop extends DesktopServices {
  @override
  bool get filesAvailable => true;

  final changes = StreamController<DesktopEvent>.broadcast();
  List<DesktopFile> selection = [];
  final saved = <String>[];
  bool pasted = false;
  int pasteRequests = 0;
  @override
  Stream<DesktopEvent> get events => changes.stream;
  @override
  Future<List<DesktopFile>> pickAttachments({
    bool paste = false,
    int? viewId,
    ValueChanged<String>? onPasteText,
  }) async {
    pasted = paste;
    if (paste) pasteRequests++;
    return selection;
  }

  @override
  Future<bool> saveAttachment(
    String name,
    Uint8List bytes, {
    int? viewId,
  }) async {
    saved.add(name);
    return true;
  }
}

class ThreadMediaFixture extends PaneBackend
    implements MediaBackend, ThreadMediaBackend {
  final uploads = <(String?, String)>[];
  final captions = <String?>[];
  bool failUpload = false;
  late final ThreadMediaFixture view = ThreadMediaFixture();
  @override
  Future<ChatBackend> createTimelineView() async => view;
  @override
  Future<void> sendAttachment(
    String room,
    String name,
    String mime,
    Uint8List bytes, {
    String? caption,
  }) async {
    uploads.add((null, name));
  }

  @override
  Future<void> sendThreadAttachment(
    String room,
    String root,
    String name,
    String mime,
    Uint8List bytes, {
    String? caption,
  }) async {
    if (failUpload) throw const ChatFailure('Thread upload unavailable');
    uploads.add((root, name));
    captions.add(caption);
  }

  @override
  Future<Uint8List> downloadAttachment(String room, String id) async =>
      Uint8List(1);
}

void main() {
  useGenericPlatform();
  genericTestWidgets(
    'attachment paste uses the primary modifier and preserves IME/AltGr input',
    (tester) async {
      final backend = _MediaBackend(), desktop = _Desktop();
      desktop.selection = [
        DesktopFile(
          name: 'Clipboard.txt',
          mime: 'text/plain',
          bytes: Uint8List(1),
        ),
      ];
      final controller = ChatController(backend)..start();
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
      final input = find.byKey(const ValueKey('message-input'));
      await tester.enterText(input, 'compose');
      final primary = defaultTargetPlatform == TargetPlatform.macOS
          ? LogicalKeyboardKey.metaLeft
          : LogicalKeyboardKey.controlLeft;
      Future<void> paste({bool alt = false}) async {
        await tester.sendKeyDownEvent(primary);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
        if (alt) await tester.sendKeyDownEvent(LogicalKeyboardKey.altRight);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
        if (alt) await tester.sendKeyUpEvent(LogicalKeyboardKey.altRight);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyUpEvent(primary);
        await tester.pumpAndSettle();
      }

      tester.testTextInput.updateEditingValue(
        const TextEditingValue(
          text: 'compose',
          composing: TextRange(start: 0, end: 7),
        ),
      );
      await paste();
      expect(desktop.pasteRequests, 0);
      await tester.enterText(input, 'Committed');
      await paste(alt: true);
      expect(desktop.pasteRequests, 0);
      await paste();
      expect(desktop.pasteRequests, 1);
      expect(find.text('Clipboard.txt'), findsOneWidget);
      expect(backend.sent, isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(controller.dispose);
      await tester.runAsync(desktop.changes.close);
    },
    variant: TargetPlatformVariant({
      TargetPlatform.macOS,
      TargetPlatform.windows,
    }),
  );
  genericTestWidgets(
    'desktop stream errors preserve composition and later drops still work',
    (tester) async {
      const failureNotice =
          'Could not open dropped files. Choose up to four nonempty files.';
      final backend = _MediaBackend();
      final desktop = _Desktop()
        ..selection = [
          DesktopFile(
            name: 'Kept.txt',
            mime: 'text/plain',
            bytes: Uint8List(1),
          ),
        ];
      final controller = ChatController(backend)..start();
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await settleController(tester, controller.dispose());
        await desktop.changes.close();
      });
      await controller.selectRoom(firstRoom);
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
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(EditableText), 'Keep this draft');
      await tester.tap(findGlassTooltip('Attach files'));
      await tester.pumpAndSettle();

      desktop.changes.addError(const FormatException('Internal event detail'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('Internal event detail'), findsNothing);
      expect(find.text(failureNotice), findsNothing);
      expect(controller.draftFor(firstRoom.id), 'Keep this draft');
      expect(find.text('Kept.txt'), findsOneWidget);
      expect(backend.sent, isEmpty);

      final destination = controller.attachmentDrops.current!;
      final route = DesktopDropContext(
        context: destination.context,
        epoch: destination.epoch,
      );
      desktop.changes.add(
        DesktopFilesDropped([
          DesktopFile(
            name: 'Later.txt',
            mime: 'text/plain',
            bytes: Uint8List(1),
          ),
        ], context: route),
      );
      await tester.pumpAndSettle();
      expect(find.text('Later.txt'), findsOneWidget);
      expect(find.text('Kept.txt'), findsOneWidget);
      expect(backend.sent, isEmpty);

      // A routed native drop failure must still produce the existing notice.
      desktop.changes.add(
        DesktopDropFailed('Could not read the file', context: route),
      );
      await tester.pumpAndSettle();
      expect(find.text(failureNotice), findsOneWidget);
      expect(find.text('Later.txt'), findsOneWidget);
      expect(find.text('Kept.txt'), findsOneWidget);
      expect(controller.draftFor(firstRoom.id), 'Keep this draft');
      expect(backend.sent, isEmpty);
      expect(tester.takeException(), isNull);
    },
  );
  genericTestWidgets(
    'user quit skips a pending attachment and stops starting the rest of its batch',
    (tester) async {
      final backend = _MediaBackend()..uploadGate = Completer<void>();
      final desktop = _Desktop()
        ..selection = [
          DesktopFile(
            name: 'first.txt',
            mime: 'text/plain',
            bytes: Uint8List.fromList([1]),
          ),
          DesktopFile(
            name: 'second.txt',
            mime: 'text/plain',
            bytes: Uint8List.fromList([2]),
          ),
        ];
      final controller = ChatController(backend);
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
      await tester.pumpAndSettle();
      await tester.tap(findGlassTooltip('Attach files'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('send-message')));
      await tester.pump();
      await tester.runAsync(
        () => controller
            .prepareWorkspaceShutdown(waitForSends: false)
            .timeout(const Duration(milliseconds: 300)),
      );
      expect(backend.sent, isEmpty);
      backend.uploadGate!.complete();
      await tester.pumpAndSettle();
      expect(backend.sent, ['first.txt']);
      expect(find.text('second.txt'), findsOneWidget);
      controller.cancelWorkspaceShutdown();
      await tester.tap(find.byKey(const ValueKey('send-message')));
      await tester.pumpAndSettle();
      expect(backend.sent, ['first.txt', 'second.txt']);
      await tester.pumpWidget(const SizedBox());
      await settleController(tester, controller.dispose());
      await desktop.changes.close();
    },
  );
  genericTestWidgets(
    'a drop reaches only the focused thread composer and failed uploads retain review',
    (tester) async {
      final backend = ThreadMediaFixture(), desktop = _Desktop();
      final main = ChatController(backend)..start();
      await main.selectRoom(firstRoom);
      await main.openThread(firstRoom, r'$root');
      final pane = main.threadPanel.value!;
      await tester.pumpWidget(
        BloatApplication(
          home: CupertinoPageScaffold(
            child: Row(
              children: [
                Expanded(
                  child: MessageComposer(
                    controller: main,
                    room: firstRoom,
                    desktop: desktop,
                  ),
                ),
                Expanded(
                  child: MessageComposer(
                    controller: pane,
                    room: firstRoom,
                    desktop: desktop,
                    threadRootId: r'$root',
                    draftKey: conversationKey(firstRoom.id, r'$root'),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final captured = main.attachmentDrops.current!;
      desktop.changes.addError(
        const FormatException('Unrouteable native event'),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      final delayedDrop = DesktopFilesDropped(
        [
          DesktopFile(
            name: 'thread.txt',
            mime: 'text/plain',
            bytes: Uint8List.fromList([1, 2, 3]),
          ),
        ],
        context: DesktopDropContext(
          context: captured.context,
          epoch: captured.epoch,
        ),
      );
      main.focusAttachmentComposer(firstRoom.id);
      desktop.changes.add(delayedDrop);
      await tester.pumpAndSettle();
      expect(
        find.text('thread.txt'),
        findsNothing,
        reason: 'A delayed thread read cannot attach to the main room.',
      );
      main.focusAttachmentComposer(conversationKey(firstRoom.id, r'$root'));
      desktop.changes.add(delayedDrop);
      await tester.pumpAndSettle();
      expect(
        find.text('thread.txt'),
        findsNothing,
        reason: 'Returning to the same thread cannot revive its old read.',
      );
      final current = main.attachmentDrops.current!;
      desktop.changes.add(
        DesktopFilesDropped(
          delayedDrop.files,
          context: DesktopDropContext(
            context: current.context,
            epoch: current.epoch,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('thread.txt'), findsOneWidget);
      expect(find.byKey(const ValueKey('staged-files')), findsOneWidget);
      final threadInput = find.descendant(
        of: find.byWidgetPredicate(
          (w) => w is MessageComposer && w.threadRootId != null,
        ),
        matching: find.byType(EditableText),
      );
      await tester.enterText(threadInput, 'Thread caption');
      backend.view.failUpload = true;
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(find.text('thread.txt'), findsOneWidget);
      expect(backend.uploads, isEmpty);
      backend.view.failUpload = false;
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(backend.view.uploads, [(r'$root', 'thread.txt')]);
      expect(backend.view.captions, ['Thread caption']);
      expect(backend.uploads, isEmpty);
      expect(find.text('thread.txt'), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
      await settleController(tester, main.dispose());
      await desktop.changes.close();
    },
  );

  genericTestWidgets(
    'picked files require review and keep selection after queue failure',
    (tester) async {
      final backend = _MediaBackend(), desktop = _Desktop();
      desktop.selection = [
        DesktopFile(
          name: 'Fixture.txt',
          mime: 'text/plain',
          bytes: Uint8List.fromList([1, 2]),
        ),
      ];
      final controller = ChatController(backend)..start();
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
      await tester.tap(findGlassTooltip('Attach files'));
      await tester.pumpAndSettle();
      expect(find.text('Fixture.txt'), findsOneWidget);
      expect(backend.sent, isEmpty);
      backend.fail = true;
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(find.text('Fixture.txt'), findsOneWidget);
      expect(find.text('Could not save upload.'), findsOneWidget);
      backend.fail = false;
      await tester.tap(find.byKey(const ValueKey('send-message')));
      await tester.pumpAndSettle();
      expect(backend.sent, ['Fixture.txt']);
      expect(find.text('Fixture.txt'), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(controller.dispose);
      await tester.runAsync(desktop.changes.close);
    },
  );
  genericTestWidgets(
    'an in-flight file keeps its submitted caption and leaves later typing in the composer',
    (tester) async {
      final backend = _MediaBackend()..uploadGate = Completer();
      final desktop = _Desktop()
        ..selection = [
          DesktopFile(
            name: 'picture.png',
            mime: 'image/png',
            bytes: Uint8List(2),
          ),
        ];
      final controller = ChatController(backend)..start();
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox());
        await tester.runAsync(controller.dispose);
        await tester.runAsync(desktop.changes.close);
      });
      await tester.pumpWidget(
        BloatApplication(
          // This covers captions; image_compression_test covers the question.
          theme: bloatTheme(
            Brightness.dark,
            preferences: const AppearancePreferences(
              askToCompressImages: false,
            ),
          ),
          home: MessageComposer(
            controller: controller,
            room: firstRoom,
            desktop: desktop,
          ),
        ),
      );
      await tester.tap(findGlassTooltip('Attach files'));
      await tester.pumpAndSettle();
      final field = find.byKey(const ValueKey('message-input'));
      await tester.enterText(field, 'Original caption');
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      await tester.enterText(field, 'My next message');
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      backend.uploadGate!.complete();
      await tester.pumpAndSettle();
      expect(backend.sent, ['picture.png']);
      expect(backend.captions, ['Original caption']);
      expect(
        tester.widget<BloatTextField>(field).controller!.text,
        'My next message',
      );
    },
  );

  genericTestWidgets(
    'partial queue failure retries only the files still staged',
    (tester) async {
      final backend = _MediaBackend()..failName = 'Two.txt';
      final desktop = _Desktop()
        ..selection = [
          DesktopFile(name: 'One.txt', mime: 'text/plain', bytes: Uint8List(1)),
          DesktopFile(name: 'Two.txt', mime: 'text/plain', bytes: Uint8List(1)),
        ];
      final controller = ChatController(backend)..start();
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
      await tester.tap(findGlassTooltip('Attach files'));
      await tester.pumpAndSettle();
      final field = find.byKey(const ValueKey('message-input'));
      expect(
        find.descendant(of: field, matching: find.text('Two.txt')),
        findsOneWidget,
      );
      await tester.enterText(field, 'Both files for review');
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(backend.sent, ['One.txt']);
      expect(find.text('One.txt'), findsNothing);
      expect(find.text('Two.txt'), findsOneWidget);
      expect(controller.draftFor(firstRoom.id), 'Both files for review');
      backend.failName = null;
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(backend.sent, ['One.txt', 'Two.txt']);
      expect(backend.captions, [null, 'Both files for review']);
      expect(controller.draftFor(firstRoom.id), isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(controller.dispose);
      await tester.runAsync(desktop.changes.close);
    },
  );
  genericTestWidgets(
    'drop and standard Paste intent stage files without sending',
    (tester) async {
      final backend = _MediaBackend(), desktop = _Desktop();
      final controller = ChatController(backend)..start();
      await controller.selectRoom(firstRoom);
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
      final captured = controller.attachmentDrops.current!;
      desktop.changes.add(
        DesktopFilesDropped(
          [
            DesktopFile(
              name: 'Dropped.txt',
              mime: 'text/plain',
              bytes: Uint8List(1),
            ),
          ],
          context: DesktopDropContext(
            context: captured.context,
            epoch: captured.epoch,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Dropped.txt'), findsOneWidget);
      // This clipboard contains only the image supplied by the native picker.
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (_) async => null,
      );
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );
      desktop.selection = [
        DesktopFile(name: 'Pasted.png', mime: 'image/png', bytes: Uint8List(1)),
      ];
      await tester.tap(find.byKey(const ValueKey('message-input')));
      await tester.pumpAndSettle();
      final editable = tester.element(find.byType(EditableText));
      Actions.invoke(
        editable,
        const PasteTextIntent(SelectionChangedCause.keyboard),
      );
      await tester.pumpAndSettle();
      expect(desktop.pasted, isTrue);
      expect(find.text('Pasted.png'), findsOneWidget);
      expect(backend.sent, isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(controller.dispose);
      await tester.runAsync(desktop.changes.close);
    },
  );
  genericTestWidgets(
    'empty native paste keeps Flutter text paste working',
    (tester) async {
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(SystemChannels.platform, null);
      });
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            SystemChannels.platform,
            (call) async => call.method == 'Clipboard.getData'
                ? {'text': 'Pasted plain text'}
                : null,
          );
      final backend = _MediaBackend(), desktop = _Desktop();
      final controller = ChatController(backend)..start();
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
      await tester.tap(find.byKey(const ValueKey('message-input')));
      await tester.pumpAndSettle();
      final primary = defaultTargetPlatform == TargetPlatform.macOS
          ? LogicalKeyboardKey.metaLeft
          : LogicalKeyboardKey.controlLeft;
      await tester.sendKeyDownEvent(primary);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
      await tester.sendKeyUpEvent(primary);
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<BloatTextField>(find.byType(BloatTextField))
            .controller!
            .text,
        'Pasted plain text',
      );
      expect(desktop.pasteRequests, 1);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(controller.dispose);
      await tester.runAsync(desktop.changes.close);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, null);
    },
    variant: TargetPlatformVariant({
      TargetPlatform.macOS,
      TargetPlatform.windows,
    }),
  );
  genericTestWidgets(
    'collapsed image loads on request and exports the original from its menu',
    (tester) async {
      const attachment = Attachment(
        name: 'Image.png',
        mime: 'image/png',
        size: 68,
        image: true,
        encrypted: true,
      );
      final desktop = _Desktop();
      var loads = 0;
      // One-pixel PNG, not private message content.
      final image = base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGNgZGL+DwABFAEG1rmmRQAAAABJRU5ErkJggg==',
      );
      await tester.pumpWidget(
        BloatApplication(
          home: CupertinoPageScaffold(
            child: AttachmentView(
              attachment: attachment,
              autoPreview: false,
              status: SendStatus.sent,
              desktop: desktop,
              load: () async {
                loads++;
                return image;
              },
            ),
          ),
        ),
      );
      expect(loads, 0);
      await tester.tap(find.text('Load preview'));
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      });
      await tester.pumpAndSettle();
      await tester.runAsync(() async {
        final stream = tester
            .widget<Image>(find.byType(Image))
            .image
            .resolve(ImageConfiguration.empty);
        final ready = Completer<void>();
        final listener = ImageStreamListener(
          (_, _) {
            if (!ready.isCompleted) ready.complete();
          },
          onError: (Object error, StackTrace? stack) {
            if (!ready.isCompleted) ready.completeError(error, stack);
          },
        );
        stream.addListener(listener);
        try {
          await ready.future.timeout(const Duration(seconds: 5));
        } finally {
          stream.removeListener(listener);
        }
      });
      await tester.pumpAndSettle();
      expect(loads, 1);
      expect(find.byType(Image), findsOneWidget);
      expect(tester.widget<Image>(find.byType(Image)).width, 256);
      expect(tester.widget<RawImage>(find.byType(RawImage)).image, isNotNull);
      expect(find.text('Image preview unavailable'), findsNothing);
      expect(find.text('Save…'), findsNothing);
      await tester.tap(find.byType(Image), buttons: kSecondaryMouseButton);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Save image…'));
      await tester.pumpAndSettle();
      expect(desktop.saved, ['Image.png']);
      await tester.runAsync(desktop.changes.close);
    },
  );
  genericTestWidgets(
    'oversized image dimensions are rejected before an image widget is created',
    (tester) async {
      final bytes = base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAIAEAAAABCAYAAACZiUteAAAANklEQVR4nO3BAQ0AAADCoPdP7WYOoAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAACAG4AFAAEdCyhIAAAAAElFTkSuQmCC',
      );
      await tester.pumpWidget(
        BloatApplication(
          home: CupertinoPageScaffold(
            child: AttachmentView(
              attachment: const Attachment(
                name: 'Wide.png',
                mime: 'image/png',
                size: 128,
                image: true,
                encrypted: true,
              ),
              status: SendStatus.sent,
              load: () async => bytes,
            ),
          ),
        ),
      );
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      });
      await tester.pumpAndSettle();
      expect(find.byType(Image), findsNothing);
      expect(find.textContaining('preview limits'), findsOneWidget);
      expect(
        tester
            .widget<BloatTextButton>(
              find.widgetWithText(BloatTextButton, 'Save…'),
            )
            .onPressed,
        isNotNull,
      );
    },
    variant: TargetPlatformVariant({
      TargetPlatform.macOS,
      TargetPlatform.windows,
    }),
  );
  genericTestWidgets(
    'failed attachment download can be retried',
    (tester) async {
      var calls = 0;
      await tester.pumpWidget(
        BloatApplication(
          home: CupertinoPageScaffold(
            child: AttachmentView(
              attachment: const Attachment(
                name: 'File',
                mime: 'application/octet-stream',
                size: 1,
                image: false,
                encrypted: true,
              ),
              status: SendStatus.sent,
              load: () async {
                calls++;
                throw const ChatFailure('Attachment unavailable.');
              },
            ),
          ),
        ),
      );
      await tester.tap(find.text('Save…'));
      await tester.pumpAndSettle();
      expect(find.text('Attachment unavailable.'), findsOneWidget);
      await tester.tap(find.text('Save…'));
      await tester.pumpAndSettle();
      expect(calls, 2);
    },
    variant: TargetPlatformVariant({
      TargetPlatform.macOS,
      TargetPlatform.windows,
    }),
  );

  genericTestWidgets('a drop routed to a covered composer closes its files', (
    tester,
  ) async {
    final backend = _MediaBackend(), desktop = _Desktop();
    final controller = ChatController(backend)..start();
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      await settleController(tester, controller.dispose());
      await desktop.changes.close();
    });
    await controller.selectRoom(firstRoom);
    // A compact inspector covers the conversation, which makes its composer
    // inactive while the room remains the attachment destination.
    controller.showInspector(ConversationInspectorPage.details);
    await tester.pumpWidget(
      BloatApplication(
        home: CupertinoPageScaffold(
          child: MessageComposer(
            controller: controller,
            room: firstRoom,
            desktop: desktop,
            active: false,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final destination = controller.attachmentDrops.current!;
    expect(destination.target, firstRoom.id);
    final closed = <String>[];
    desktop.changes.add(
      DesktopFilesDropped(
        [
          DesktopFile.decode(
            {
              'id': 'dropped',
              'name': 'dropped.txt',
              'mime': 'text/plain',
              'size': 1,
            },
            read: (_, _, _) async => Uint8List(1),
            close: (id) async => closed.add(id),
          ),
        ],
        context: DesktopDropContext(
          context: destination.context,
          epoch: destination.epoch,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(closed, ['dropped']);
    expect(find.text('dropped.txt'), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
