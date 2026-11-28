import 'dart:async';
import 'dart:convert';

import 'package:bloat/app/glass_widgets.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/features/media/attachment_view.dart';
import 'package:bloat/features/media/image_viewer.dart';
import 'package:bloat/platform/desktop_services.dart';
import 'package:desktop_services/desktop_services.dart'
    show DesktopErrorCode, DesktopException;
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/glass_finders.dart';

const _streamsReason =
    'This destination has additional file streams that could not be kept, '
    'so it was not replaced. Choose another filename.';
const _markReason =
    'The file could not be marked as downloaded from the Internet, '
    'so it was not saved. Choose another folder.';

class _Desktop extends DesktopServices {
  Uint8List? copied;
  @override
  Future<void> copyImage(Uint8List bytes) async {
    copied = bytes;
  }

  final saved = <(String, Uint8List, int?)>[];
  Object? saveError, beginSaveError;
  final beganSaves = <String>[];
  @override
  bool get filesAvailable => true;
  @override
  Future<bool> saveAttachment(
    String name,
    Uint8List bytes, {
    int? viewId,
  }) async {
    if (saveError case final error?) throw error;
    saved.add((name, bytes, viewId));
    return true;
  }

  @override
  Future<DesktopFileSave?> beginFileSave(String name, {int? viewId}) async {
    beganSaves.add(name);
    if (beginSaveError case final error?) throw error;
    return null;
  }
}

void main() {
  final bytes = base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGNgZGL+DwABFAEG1rmmRQAAAABJRU5ErkJggg==',
  );

  testWidgets('image viewer zooms, fits and closes with Escape', (
    tester,
  ) async {
    await tester.pumpWidget(
      BloatApplication(
        home: Builder(
          builder: (context) => BloatTextButton(
            onPressed: () => showBloatDialog<void>(
              context: context,
              builder: (_) => ImageViewer(bytes: bytes, name: 'Picture.png'),
            ),
            child: const Text('Open'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    final interactive = tester.widget<InteractiveViewer>(
      find.byType(InteractiveViewer),
    );
    expect(interactive.transformationController!.value.getMaxScaleOnAxis(), 1);
    await tester.tap(findGlassTooltip('Zoom in'));
    await tester.pump();
    expect(
      interactive.transformationController!.value.getMaxScaleOnAxis(),
      greaterThan(1),
    );
    await tester.tap(find.text('Fit'));
    await tester.pump();
    expect(interactive.transformationController!.value.getMaxScaleOnAxis(), 1);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.byType(ImageViewer), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a slow inline preview keeps the following message in place', (
    tester,
  ) async {
    final download = Completer<Uint8List>();
    await tester.pumpWidget(
      BloatApplication(
        home: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            AttachmentView(
              attachment: Attachment(
                name: 'Picture.png',
                mime: 'image/png',
                size: bytes.length,
                image: true,
                encrypted: true,
              ),
              status: SendStatus.sent,
              load: () => download.future,
            ),
            const Text('Following message'),
          ],
        ),
      ),
    );
    final following = find.text('Following message');
    final before = tester.getTopLeft(following);
    expect(find.bySemanticsLabel('Loading image preview'), findsOneWidget);
    download.complete(bytes);
    await tester.pump();
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 25)),
    );
    await tester.pumpAndSettle();
    expect(find.byType(Image), findsOneWidget);
    expect(tester.getTopLeft(following), before);
  });

  testWidgets(
    'opening an image reuses verified preview bytes without another download',
    (tester) async {
      var downloads = 0;
      var forwards = 0;
      final desktop = _Desktop();
      await tester.pumpWidget(
        BloatApplication(
          home: Center(
            child: AttachmentView(
              desktop: desktop,
              onForward: () async {
                forwards++;
              },
              attachment: Attachment(
                name: 'Picture.png',
                mime: 'image/png',
                size: bytes.length,
                image: true,
                encrypted: true,
              ),
              status: SendStatus.sent,
              load: () async {
                downloads++;
                return bytes;
              },
            ),
          ),
        ),
      );
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      });
      await tester.pumpAndSettle();
      expect(find.text('Save…'), findsNothing);
      expect(find.text('Load preview'), findsNothing);
      await tester.tap(find.byType(Image), buttons: kSecondaryMouseButton);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Copy image'));
      await tester.pumpAndSettle();
      expect(desktop.copied, same(bytes));
      expect(find.text('Image copied.'), findsOneWidget);
      await tester.tap(find.byType(Image), buttons: kSecondaryMouseButton);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Forward…'));
      await tester.pumpAndSettle();
      expect(forwards, 1);
      expect(downloads, 1);
      await tester.tap(find.byType(Image));
      await tester.pumpAndSettle();
      expect(find.byType(ImageViewer), findsOneWidget);
      expect(downloads, 1);
      await tester.tap(
        find.descendant(
          of: find.byType(ImageViewer),
          matching: find.text('Save…'),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Image saved.'), findsOneWidget);
      expect(desktop.saved.single.$1, 'Picture.png');
      expect(desktop.saved.single.$2, same(bytes));
      expect(
        desktop.saved.single.$3,
        defaultTargetPlatform == TargetPlatform.macOS
            ? tester.view.viewId
            : null,
      );
      expect(downloads, 1);
    },
  );

  testWidgets(
    'the context menu on a reply thumbnail copies and saves the original',
    (tester) async {
      final desktop = _Desktop();
      final thumbnail = Uint8List.fromList(bytes);
      await tester.pumpWidget(
        BloatApplication(
          home: Center(
            child: AttachmentView(
              quoted: true,
              desktop: desktop,
              status: SendStatus.sent,
              attachment: Attachment(
                name: 'Picture.png',
                mime: 'image/png',
                size: bytes.length,
                image: true,
                encrypted: true,
              ),
              loadThumbnail: () async => thumbnail,
              load: () async => bytes,
            ),
          ),
        ),
      );
      Future<void> settleImage() async {
        await tester.pump();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pumpAndSettle();
      }

      await settleImage();
      for (final action in ['Copy image', 'Save image…']) {
        await tester.tap(find.byType(Image), buttons: kSecondaryMouseButton);
        await tester.pumpAndSettle();
        await tester.tap(find.text(action));
        await settleImage();
      }
      expect(desktop.copied, same(bytes));
      expect(desktop.saved.single.$2, same(bytes));
      expect(find.byType(ImageViewer), findsNothing);
    },
  );

  Future<void> settlePreview(WidgetTester tester) async {
    // ImageDescriptor.encoded completes on the engine's real async clock.
    for (var i = 0; i < 100 && find.byType(Image).evaluate().isEmpty; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump();
    }
    await tester.pumpAndSettle();
  }

  Future<void> chooseFromMenu(WidgetTester tester, String action) async {
    await tester.tap(find.byType(Image), buttons: kSecondaryMouseButton);
    await tester.pumpAndSettle();
    await tester.tap(find.text(action));
    await tester.pumpAndSettle();
  }

  testWidgets('a sticker reports its menu Save and Copy below it', (
    tester,
  ) async {
    final desktop = _Desktop()
      ..saveError = PlatformException(
        code: 'attachment',
        message: _streamsReason,
      );
    await tester.pumpWidget(
      BloatApplication(
        home: Center(
          child: AttachmentView(
            sticker: true,
            desktop: desktop,
            status: SendStatus.sent,
            attachment: Attachment(
              name: 'Sticker.png',
              mime: 'image/png',
              size: bytes.length,
              image: true,
              encrypted: false,
            ),
            load: () async => bytes,
          ),
        ),
      ),
    );
    await settlePreview(tester);
    await chooseFromMenu(tester, 'Save image…');
    expect(find.text(_streamsReason), findsOneWidget);
    expect(find.textContaining('Try again'), findsNothing);
    expect(desktop.saved, isEmpty);
    // An unknown failure keeps the generic text.
    desktop.saveError = StateError('unavailable');
    await chooseFromMenu(tester, 'Save image…');
    expect(find.text('Could not save the image. Try again.'), findsOneWidget);
    desktop.saveError = null;
    await chooseFromMenu(tester, 'Save image…');
    expect(find.text('Image saved.'), findsOneWidget);
    expect(find.textContaining('Could not save'), findsNothing);
    expect(desktop.saved.single.$1, 'Sticker.png');
    await chooseFromMenu(tester, 'Copy image');
    expect(find.text('Image copied.'), findsOneWidget);
    expect(desktop.copied, same(bytes));
    expect(find.byType(ImageViewer), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a large sticker reports a failed menu Save below it', (
    tester,
  ) async {
    final desktop = _Desktop()
      ..beginSaveError = const DesktopException(
        DesktopErrorCode.failed,
        _markReason,
      );
    await tester.pumpWidget(
      BloatApplication(
        home: Center(
          child: AttachmentView(
            sticker: true,
            desktop: desktop,
            status: SendStatus.sent,
            attachment: const Attachment(
              name: 'Sticker.png',
              mime: 'image/png',
              size: 17 * 1024 * 1024,
              image: true,
              encrypted: false,
            ),
            loadThumbnail: () async => bytes,
            load: () async => throw StateError('original must not load'),
            stream: () => Stream.value(Uint8List(1)),
          ),
        ),
      ),
    );
    await settlePreview(tester);
    await chooseFromMenu(tester, 'Save image…');
    expect(desktop.beganSaves, ['Sticker.png']);
    expect(find.text(_markReason), findsOneWidget);
    expect(find.textContaining('Try again'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('zoom controls respect bounds and zooming out clears pan', (
    tester,
  ) async {
    await tester.pumpWidget(
      BloatApplication(
        home: ImageViewer(bytes: bytes, name: 'Picture.png'),
      ),
    );
    final transform = tester
        .widget<InteractiveViewer>(find.byType(InteractiveViewer))
        .transformationController!;
    BloatIconButton button(String tooltip) => tester.widget<BloatIconButton>(
      find.byWidgetPredicate(
        (widget) => widget is BloatIconButton && widget.tooltip == tooltip,
      ),
    );
    expect(button('Zoom out').onPressed, isNull);
    for (var i = 0; i < 8; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.equal);
      await tester.pump();
    }
    expect(transform.value.getMaxScaleOnAxis(), 8);
    expect(button('Zoom in').onPressed, isNull);
    expect(find.text('8.0×'), findsOneWidget);
    transform.value = Matrix4.identity()
      ..translateByDouble(-40, -25, 0, 1)
      ..scaleByDouble(1.2, 1.2, 1, 1);
    await tester.pump();
    await tester.tap(findGlassTooltip('Zoom out'));
    await tester.pump();
    expect(transform.value, Matrix4.identity());
    expect(find.text('1.0×'), findsOneWidget);
  });

  testWidgets('double-click zooms around the image and fits again', (
    tester,
  ) async {
    await tester.pumpWidget(
      BloatApplication(
        home: ImageViewer(bytes: bytes, name: 'Picture.png'),
      ),
    );
    final transform = tester
        .widget<InteractiveViewer>(find.byType(InteractiveViewer))
        .transformationController!;
    final image = find.byType(Image);
    await tester.tap(image);
    await tester.pump(const Duration(milliseconds: 80));
    await tester.tap(image);
    await tester.pumpAndSettle();
    expect(transform.value.getMaxScaleOnAxis(), 2);
    await tester.tap(image);
    await tester.pump(const Duration(milliseconds: 80));
    await tester.tap(image);
    await tester.pumpAndSettle();
    expect(transform.value, Matrix4.identity());
  });

  testWidgets('save handles pending, cancellation, errors and retry locally', (
    tester,
  ) async {
    var calls = 0;
    var save = Completer<bool>();
    await tester.pumpWidget(
      BloatApplication(
        home: ImageViewer(
          bytes: bytes,
          name: 'Picture.png',
          onSave: () {
            calls++;
            return save.future;
          },
        ),
      ),
    );
    await tester.tap(find.text('Save…'));
    await tester.pump();
    expect(find.text('Saving…'), findsOneWidget);
    await tester.tap(find.text('Saving…'));
    expect(calls, 1);
    save.complete(false);
    await tester.pumpAndSettle();
    expect(find.text('Image saved.'), findsNothing);
    save = Completer<bool>();
    await tester.tap(find.text('Save…'));
    save.completeError(StateError('unavailable'));
    await tester.pumpAndSettle();
    // An unknown failure keeps the safe generic text.
    expect(find.text('Could not save this image. Try again.'), findsOneWidget);
    save = Completer<bool>();
    await tester.tap(find.text('Save…'));
    save.completeError(
      PlatformException(code: 'attachment', message: _streamsReason),
    );
    await tester.pumpAndSettle();
    expect(find.text(_streamsReason), findsOneWidget);
    expect(find.text('Could not save this image. Try again.'), findsNothing);
    save = Completer<bool>();
    await tester.tap(find.text('Save…'));
    save.complete(true);
    await tester.pumpAndSettle();
    expect(find.text('Image saved.'), findsOneWidget);
    expect(find.text(_streamsReason), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('save shows the platform reason instead of a generic retry', (
    tester,
  ) async {
    Object failure = const DesktopException(
      DesktopErrorCode.failed,
      _markReason,
    );
    await tester.pumpWidget(
      BloatApplication(
        home: ImageViewer(
          bytes: bytes,
          name: 'Picture.png',
          onSave: () async => throw failure,
        ),
      ),
    );
    await tester.tap(find.text('Save…'));
    await tester.pumpAndSettle();
    expect(find.text(_markReason), findsOneWidget);
    expect(find.textContaining('Try again'), findsNothing);
    // A reason with no text falls back to the generic message.
    failure = PlatformException(code: 'attachment', message: '  ');
    await tester.tap(find.text('Save…'));
    await tester.pumpAndSettle();
    expect(find.text('Could not save this image. Try again.'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a large sticker save failure is shown in the viewer', (
    tester,
  ) async {
    final desktop = _Desktop()
      ..beginSaveError = const DesktopException(
        DesktopErrorCode.failed,
        _markReason,
      );
    await tester.pumpWidget(
      BloatApplication(
        home: Center(
          child: AttachmentView(
            sticker: true,
            desktop: desktop,
            status: SendStatus.sent,
            attachment: const Attachment(
              name: 'Sticker.png',
              mime: 'image/png',
              size: 17 * 1024 * 1024,
              image: true,
              encrypted: false,
            ),
            loadThumbnail: () async => bytes,
            load: () async => throw StateError('original must not load'),
            stream: () => Stream.value(Uint8List(1)),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 25)),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('Sticker: Sticker.png'));
    await tester.pumpAndSettle();
    expect(find.byType(ImageViewer), findsOneWidget);
    await tester.tap(
      find.descendant(
        of: find.byType(ImageViewer),
        matching: find.text('Save…'),
      ),
    );
    await tester.pumpAndSettle();
    expect(desktop.beganSaves, ['Sticker.png']);
    expect(
      find.descendant(
        of: find.byType(ImageViewer),
        matching: find.text(_markReason),
      ),
      findsOneWidget,
    );
    expect(find.text('Image saved.'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a video sticker shows no playback notice', (tester) async {
    await tester.pumpWidget(
      BloatApplication(
        home: Center(
          child: AttachmentView(
            sticker: true,
            desktop: _Desktop(),
            status: SendStatus.sent,
            attachment: Attachment(
              name: 'Sticker.webm',
              mime: 'video/webm',
              size: bytes.length,
              image: true,
              encrypted: false,
            ),
            loadThumbnail: () async => bytes,
            load: () async => bytes,
          ),
        ),
      ),
    );
    await settlePreview(tester);
    expect(find.bySemanticsLabel('Sticker: Sticker.webm'), findsOneWidget);
    expect(find.textContaining('Playback'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a large sticker that changes while its viewer is open says so', (
    tester,
  ) async {
    final desktop = _Desktop();
    Widget sticker(String revision) => BloatApplication(
      home: Center(
        child: AttachmentView(
          sticker: true,
          desktop: desktop,
          status: SendStatus.sent,
          attachment: Attachment(
            name: 'Sticker.png',
            mime: 'image/png',
            size: 17 * 1024 * 1024,
            image: true,
            encrypted: false,
            contentRevision: revision,
          ),
          loadThumbnail: () async => bytes,
          load: () async => throw StateError('original must not load'),
          stream: () => Stream.value(Uint8List(1)),
        ),
      ),
    );
    await tester.pumpWidget(sticker(''));
    await tester.pump();
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 25)),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('Sticker: Sticker.png'));
    await tester.pumpAndSettle();
    expect(find.byType(ImageViewer), findsOneWidget);
    // An edit replaces the sticker's media while the viewer stays open.
    await tester.pumpWidget(sticker('edited'));
    await tester.pump();
    await tester.tap(
      find.descendant(
        of: find.byType(ImageViewer),
        matching: find.text('Save…'),
      ),
    );
    await tester.pumpAndSettle();
    expect(desktop.beganSaves, isEmpty);
    expect(
      find.descendant(
        of: find.byType(ImageViewer),
        matching: find.text(
          'This attachment changed while it was being saved. Try again.',
        ),
      ),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('a large sticker whose row is gone says so in its viewer', (
    tester,
  ) async {
    final desktop = _Desktop();
    Widget host({required bool shown}) => BloatApplication(
      home: Center(
        child: shown
            ? AttachmentView(
                sticker: true,
                desktop: desktop,
                status: SendStatus.sent,
                attachment: Attachment(
                  name: 'Sticker.png',
                  mime: 'image/png',
                  size: 17 * 1024 * 1024,
                  image: true,
                  encrypted: false,
                ),
                loadThumbnail: () async => bytes,
                load: () async => throw StateError('original must not load'),
                stream: () => Stream.value(Uint8List(1)),
              )
            : const SizedBox(),
      ),
    );
    await tester.pumpWidget(host(shown: true));
    await tester.pump();
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 25)),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('Sticker: Sticker.png'));
    await tester.pumpAndSettle();
    expect(find.byType(ImageViewer), findsOneWidget);
    // The timeline drops the row while the viewer stays open; its media did
    // not change.
    await tester.pumpWidget(host(shown: false));
    await tester.pump();
    await tester.tap(
      find.descendant(
        of: find.byType(ImageViewer),
        matching: find.text('Save…'),
      ),
    );
    await tester.pumpAndSettle();
    expect(desktop.beganSaves, isEmpty);
    expect(
      find.descendant(
        of: find.byType(ImageViewer),
        matching: find.text(
          'This attachment is no longer shown. Save it from the conversation.',
        ),
      ),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('a replaced image resets zoom and ignores old save feedback', (
    tester,
  ) async {
    final save = Completer<bool>();
    Widget viewer(String name) => BloatApplication(
      home: ImageViewer(bytes: bytes, name: name, onSave: () => save.future),
    );
    await tester.pumpWidget(viewer('First.png'));
    await tester.tap(findGlassTooltip('Zoom in'));
    await tester.pump();
    await tester.tap(find.text('Save…'));
    await tester.pump();
    await tester.pumpWidget(viewer('Next.png'));
    save.complete(true);
    await tester.pumpAndSettle();
    expect(find.text('Next.png'), findsOneWidget);
    expect(find.text('Image saved.'), findsNothing);
    expect(find.text('1.0×'), findsOneWidget);
    expect(find.text('Save…'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('viewer controls fit a narrow window with large text', (
    tester,
  ) async {
    tester.view.reset();
    tester.view.physicalSize = const Size(480, 420);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      BloatApplication(
        home: MediaQuery(
          data: const MediaQueryData(textScaler: TextScaler.linear(2)),
          child: ImageViewer(
            bytes: bytes,
            name: 'A long image file name that does not fit.png',
            onSave: () async => true,
          ),
        ),
      ),
    );
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(find.text('Save…').hitTestable(), findsOneWidget);
    expect(findGlassTooltip('Close image').hitTestable(), findsOneWidget);
    await tester.tap(find.text('Save…'));
    await tester.pumpAndSettle();
    expect(find.text('Image saved.'), findsOneWidget);
  });
}
