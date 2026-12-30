import 'dart:async';
import 'dart:math';
import 'dart:ui' as ui;

import 'package:bloat/app/appearance_updates.dart';
import 'package:bloat/app/native_app.dart';
import 'package:bloat/app/theme.dart';
import 'package:bloat/core/appearance.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/media_backend.dart';
import 'package:bloat/core/thread_backend.dart';
import 'package:bloat/features/composer/image_compression.dart';
import 'package:bloat/features/composer/message_composer.dart';
import 'package:bloat/platform/desktop_services.dart';
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;

import 'chat_controller_test.dart'
    show ControlledBackend, firstRoom, secondRoom;
import 'media_test.dart' show ThreadMediaFixture;
import 'support/generic_platform.dart';
import 'support/glass_finders.dart';
import 'thread_panes_test.dart' show settleController;

/// A photo-like image: a gradient with sensor-like noise, which PNG stores
/// poorly and JPEG well.
img.Image _photo(int width, int height, {bool transparent = false}) {
  final random = Random(1);
  final image = img.Image(width: width, height: height, numChannels: 4);
  for (final pixel in image) {
    int noisy(int value) => (value + random.nextInt(33) - 16).clamp(0, 255);
    pixel
      ..r = noisy(pixel.x * 255 ~/ width)
      ..g = noisy(pixel.y * 255 ~/ height)
      ..b = noisy(128)
      ..a = transparent && pixel.x < width ~/ 2 ? 0 : 255;
  }
  return image;
}

Uint8List _png(int width, int height, {bool transparent = false}) =>
    img.encodePng(_photo(width, height, transparent: transparent));

Future<(int, int)> _size(Uint8List bytes) async {
  final codec = await ui.instantiateImageCodec(bytes);
  final image = (await codec.getNextFrame()).image;
  final size = (image.width, image.height);
  image.dispose();
  codec.dispose();
  return size;
}

class _Sent {
  const _Sent(this.roomId, this.name, this.mime, this.bytes, this.caption);
  final String roomId, name, mime;
  final Uint8List bytes;
  final String? caption;
}

class _MediaBackend extends ControlledBackend implements MediaBackend {
  final sent = <_Sent>[];
  @override
  Future<void> sendAttachment(
    String roomId,
    String name,
    String mime,
    Uint8List bytes, {
    String? caption,
  }) async => sent.add(_Sent(roomId, name, mime, bytes, caption));

  @override
  Future<Uint8List> downloadAttachment(String roomId, String id) async =>
      Uint8List(1);
}

class _DelayedPhoto extends DesktopFile {
  _DelayedPhoto(Uint8List bytes)
    : super(name: 'photo.png', mime: 'image/png', bytes: bytes);

  final ready = Completer<void>();
  bool closed = false;

  @override
  bool get isStreamed => true;

  @override
  Stream<Uint8List> openRead() async* {
    await ready.future;
    if (closed) throw StateError('File already closed');
    yield bytes;
  }

  @override
  Future<void> close() async => closed = true;
}

class _Desktop extends DesktopServices {
  _Desktop(this.selection);
  final List<DesktopFile> selection;
  final changes = StreamController<DesktopEvent>.broadcast();
  @override
  bool get filesAvailable => true;
  @override
  Stream<DesktopEvent> get events => changes.stream;
  @override
  Future<List<DesktopFile>> pickAttachments({
    bool paste = false,
    int? viewId,
    ValueChanged<String>? onPasteText,
  }) async => selection;
}

void main() {
  useGenericPlatform();

  group('compressImage', () {
    genericTestWidgets('scales an opaque image down and sends it as JPEG', (
      tester,
    ) async {
      await tester.runAsync(() async {
        final original = _png(3000, 1500);
        final result = (await compressImage(original, 'photo.PNG'))!;
        expect(result.name, 'photo.jpg');
        expect(result.mime, 'image/jpeg');
        expect(result.bytes.length, lessThan(original.length));
        expect(await _size(result.bytes), (compressedImageMaxEdge, 1024));
      });
    });

    genericTestWidgets('keeps transparency as PNG and scales the taller side', (
      tester,
    ) async {
      await tester.runAsync(() async {
        final result = (await compressImage(
          _png(1000, 3000, transparent: true),
          'sticker',
        ))!;
        expect(result.name, 'sticker.png');
        expect(result.mime, 'image/png');
        expect(await _size(result.bytes), (683, compressedImageMaxEdge));
      });
    });

    genericTestWidgets('keeps the color of translucent PNG pixels', (
      tester,
    ) async {
      await tester.runAsync(() async {
        final source = img.Image(width: 128, height: 128, numChannels: 4);
        img.fill(source, color: img.ColorRgba8(240, 80, 20, 128));
        final result = await compressImage(
          img.encodePng(source, level: 0),
          'alpha.png',
          maxEdge: 64,
        );
        final pixel = img.decodePng(result!.bytes)!.getPixel(5, 5);
        expect(pixel.a, 128);
        expect(pixel.r, closeTo(240, 2));
        expect(pixel.g, closeTo(80, 2));
        expect(pixel.b, closeTo(20, 2));
      });
    });

    genericTestWidgets('leaves unreadable or already small images alone', (
      tester,
    ) async {
      await tester.runAsync(() async {
        expect(
          await compressImage(Uint8List.fromList([1, 2, 3]), 'a.png'),
          isNull,
        );
        final small = img.encodeJpg(_photo(64, 64), quality: 30);
        expect(await compressImage(small, 'small.jpg'), isNull);
      });
    });

    test('only still image types within the size limit qualify', () {
      expect(canCompressImage('image/jpeg', 10), isTrue);
      expect(canCompressImage('IMAGE/PNG', 10), isTrue);
      expect(canCompressImage('image/gif', 10), isFalse);
      expect(canCompressImage('image/svg+xml', 10), isFalse);
      expect(canCompressImage('text/plain', 10), isFalse);
      expect(canCompressImage('image/png', 0), isFalse);
      expect(
        canCompressImage('image/png', compressibleImageMaxBytes + 1),
        isFalse,
      );
    });
  });

  test('compression is off and asked about by default', () {
    const defaults = AppearancePreferences();
    expect(defaults.compressImages, isFalse);
    expect(defaults.askToCompressImages, isTrue);
    final restored = AppearancePreferences.fromJson({});
    expect(restored.compressImages, isFalse);
    expect(restored.askToCompressImages, isTrue);
    final saved = AppearancePreferences.fromJson(
      const AppearancePreferences(
        compressImages: true,
        askToCompressImages: false,
      ).toJson(),
    );
    expect(saved.compressImages, isTrue);
    expect(saved.askToCompressImages, isFalse);
  });

  group('composer', () {
    late Uint8List photo;
    setUpAll(() => photo = _png(3000, 1500));

    Future<(_MediaBackend, List<AppearancePreferences>)> stage(
      WidgetTester tester, {
      AppearancePreferences preferences = const AppearancePreferences(),
      DesktopFile? file,
      List<DesktopFile> others = const [],
      ValueListenable<bool>? active,
    }) async {
      final backend = _MediaBackend();
      file ??= DesktopFile(name: 'photo.png', mime: 'image/png', bytes: photo);
      final desktop = _Desktop([file, ...others]);
      final changes = <AppearancePreferences>[];
      final controller = ChatController(backend)..start();
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await settleController(tester, controller.dispose());
        await desktop.changes.close();
      });
      await controller.selectRoom(firstRoom);
      await tester.pumpWidget(
        BloatApplication(
          theme: bloatTheme(Brightness.dark, preferences: preferences),
          home: AppearanceUpdates(
            onChanged: changes.add,
            child: CupertinoPageScaffold(
              child: ValueListenableBuilder(
                valueListenable: active ?? ValueNotifier(true),
                builder: (_, active, _) => MessageComposer(
                  controller: controller,
                  room: firstRoom,
                  desktop: desktop,
                  active: active,
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(findGlassTooltip('Attach files'));
      await tester.pumpAndSettle();
      expect(find.text(file.name), findsOneWidget);
      return (backend, changes);
    }

    Future<void> waitFor(WidgetTester tester, bool Function() done) async {
      for (var i = 0; i < 300 && !done(); i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
      }
      expect(done(), isTrue);
    }

    Future<void> untilSent(WidgetTester tester, _MediaBackend backend) async {
      await waitFor(tester, () => backend.sent.isNotEmpty);
      await tester.pumpAndSettle();
    }

    // A question waits for an answer; a send without one starts compressing
    // at once, whose progress indicator never settles.
    Future<void> send(WidgetTester tester, {bool asks = true}) async {
      await tester.tap(find.byKey(const ValueKey('send-message')));
      if (asks) {
        await tester.pumpAndSettle();
      } else {
        await tester.pump();
      }
    }

    genericTestWidgets('asks first and compresses when chosen', (tester) async {
      final (backend, changes) = await stage(tester);
      await send(tester);
      expect(find.text('Compress this image?'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('send-compressed-images')));
      await untilSent(tester, backend);
      expect(backend.sent.single.name, 'photo.jpg');
      expect(backend.sent.single.mime, 'image/jpeg');
      expect(backend.sent.single.bytes.length, lessThan(photo.length));
      expect(changes, isEmpty);
    });

    genericTestWidgets(
      'don’t ask again saves the choice and sends the original',
      (tester) async {
        final (backend, changes) = await stage(tester);
        await send(tester);
        await tester.tap(
          find.byKey(const ValueKey('compress-images-remember')),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('send-original-images')));
        await untilSent(tester, backend);
        expect(backend.sent.single.name, 'photo.png');
        expect(backend.sent.single.bytes, same(photo));
        expect(changes.single.compressImages, isFalse);
        expect(changes.single.askToCompressImages, isFalse);
      },
    );

    genericTestWidgets('cancel keeps the attachment unsent', (tester) async {
      final (backend, changes) = await stage(tester);
      await send(tester);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(find.text('Compress this image?'), findsNothing);
      expect(find.text('photo.png'), findsOneWidget);
      expect(backend.sent, isEmpty);
      expect(changes, isEmpty);
    });

    genericTestWidgets('other files are sent without asking', (tester) async {
      final (backend, _) = await stage(
        tester,
        file: DesktopFile(name: 'notes.txt', mime: 'text/plain', bytes: photo),
      );
      await send(tester, asks: false);
      expect(find.text('Compress this image?'), findsNothing);
      await untilSent(tester, backend);
      expect(backend.sent.single.name, 'notes.txt');
    });

    const automatic = AppearancePreferences(
      compressImages: true,
      askToCompressImages: false,
    );
    final confirmOriginal = find.byKey(const ValueKey('confirm-send-original'));

    genericTestWidgets(
      'an already small JPEG with GPS needs separate consent',
      (tester) async {
        final source = _photo(64, 64);
        source.exif.gpsIfd.setGpsLocation(latitude: 50.05, longitude: 10.20);
        final bytes = img.encodeJpg(source, quality: 10);
        expect(img.decodeJpg(bytes)!.exif.gpsIfd[1], isNotNull);
        final (backend, _) = await stage(
          tester,
          file: DesktopFile(name: 'gps.jpg', mime: 'image/jpeg', bytes: bytes),
        );
        await send(tester);
        await tester.tap(find.byKey(const ValueKey('send-compressed-images')));
        await waitFor(tester, () => confirmOriginal.evaluate().isNotEmpty);
        await tester.pump(const Duration(milliseconds: 200));
        expect(find.textContaining('your location'), findsOneWidget);
        expect(backend.sent, isEmpty);
        await tester.tap(find.text('Cancel'));
        await tester.pumpAndSettle();
        expect(find.text('gps.jpg'), findsOneWidget);
        expect(backend.sent, isEmpty);
      },
    );

    genericTestWidgets(
      'automatic compression asks before sending unreadable image bytes',
      (tester) async {
        final bytes = Uint8List.fromList([1, 2, 3]);
        final (backend, changes) = await stage(
          tester,
          preferences: automatic,
          file: DesktopFile(
            name: 'invalid.jpg',
            mime: 'image/jpeg',
            bytes: bytes,
          ),
        );
        await send(tester, asks: false);
        await waitFor(tester, () => confirmOriginal.evaluate().isNotEmpty);
        await tester.pump(const Duration(milliseconds: 200));
        expect(backend.sent, isEmpty);
        await tester.tap(confirmOriginal);
        await untilSent(tester, backend);
        expect(backend.sent.single.bytes, same(bytes));
        expect(changes, isEmpty);
      },
    );

    genericTestWidgets(
      'a file compressing during navigation goes to the original room',
      (tester) async {
        final file = _DelayedPhoto(_png(256, 128));
        final (backend, _) = await stage(
          tester,
          preferences: automatic,
          file: file,
        );
        final composer = tester.widget<MessageComposer>(
          find.byType(MessageComposer),
        );
        final controller = composer.controller;
        await tester.enterText(find.byType(EditableText), 'Original caption');
        await send(tester, asks: false);
        expect(controller.pendingSubmissions.value, contains(firstRoom.id));
        await controller.selectRoom(secondRoom);
        await tester.pumpWidget(
          BloatApplication(
            home: MessageComposer(
              controller: controller,
              room: secondRoom,
              desktop: composer.desktop,
            ),
          ),
        );
        expect(file.closed, isFalse);
        file.ready.complete();
        await waitFor(
          tester,
          () => controller.pendingSubmissions.value.isEmpty,
        );
        expect(file.closed, isTrue);
        expect(backend.sent.single.roomId, firstRoom.id);
        expect(backend.sent.single.name, 'photo.jpg');
        expect(backend.sent.single.caption, 'Original caption');
      },
    );

    genericTestWidgets(
      'closing a thread while compressing preserves its destination',
      (tester) async {
        const root = r'$root';
        final backend = ThreadMediaFixture();
        final controller = ChatController(backend)..start();
        final file = _DelayedPhoto(_png(256, 128));
        final desktop = _Desktop([file]);
        addTearDown(() async {
          await tester.pumpWidget(const SizedBox.shrink());
          await settleController(tester, controller.dispose());
          await desktop.changes.close();
        });
        await controller.selectRoom(firstRoom);
        await controller.openThread(firstRoom, root);
        final key = conversationKey(firstRoom.id, root);
        await tester.pumpWidget(
          BloatApplication(
            theme: bloatTheme(Brightness.dark, preferences: automatic),
            home: CupertinoPageScaffold(
              child: MessageComposer(
                controller: controller.threadPanel.value!,
                room: firstRoom,
                threadRootId: root,
                draftKey: key,
                desktop: desktop,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(findGlassTooltip('Attach files'));
        await tester.pumpAndSettle();
        await send(tester, asks: false);
        expect(controller.pendingSubmissions.value, contains(key));
        await tester.pumpWidget(const SizedBox.shrink());
        await settleController(tester, controller.closeThread());
        file.ready.complete();
        await waitFor(
          tester,
          () => controller.pendingSubmissions.value.isEmpty,
        );
        expect(backend.uploads, [(root, 'photo.jpg')]);
        expect(backend.view.uploads, isEmpty);
        expect(file.closed, isTrue);
      },
    );

    // A thread or the room details over a narrow chat keep its composer, but
    // it is no longer active.
    genericTestWidgets('a covered chat still sends its other files', (
      tester,
    ) async {
      final file = _DelayedPhoto(_png(256, 128)), active = ValueNotifier(true);
      final (backend, _) = await stage(
        tester,
        preferences: automatic,
        file: file,
        others: [
          DesktopFile(name: 'notes.txt', mime: 'text/plain', bytes: photo),
        ],
        active: active,
      );
      await send(tester, asks: false);
      active.value = false;
      await tester.pump();
      file.ready.complete();
      await waitFor(tester, () => backend.sent.length == 2);
      expect(backend.sent.first.name, 'photo.jpg');
      expect(backend.sent.last.name, 'notes.txt');
    });

    genericTestWidgets('a covered chat keeps an image it cannot compress', (
      tester,
    ) async {
      final file = _DelayedPhoto(Uint8List.fromList([1, 2, 3]));
      final active = ValueNotifier(true);
      final (backend, _) = await stage(
        tester,
        preferences: automatic,
        file: file,
        active: active,
      );
      final controller = tester
          .widget<MessageComposer>(find.byType(MessageComposer))
          .controller;
      await send(tester, asks: false);
      active.value = false;
      await tester.pump();
      file.ready.complete();
      await waitFor(tester, () => controller.pendingSubmissions.value.isEmpty);
      await tester.pumpAndSettle();
      expect(confirmOriginal, findsNothing);
      expect(backend.sent, isEmpty);
      expect(find.text('photo.png'), findsOneWidget);
    });

    genericTestWidgets('quitting while compressing prevents a new upload', (
      tester,
    ) async {
      final file = _DelayedPhoto(_png(256, 128));
      final (backend, _) = await stage(
        tester,
        preferences: automatic,
        file: file,
      );
      final controller = tester
          .widget<MessageComposer>(find.byType(MessageComposer))
          .controller;
      await send(tester, asks: false);
      expect(controller.pendingSubmissions.value, contains(firstRoom.id));
      await tester.runAsync(
        () => controller.prepareWorkspaceShutdown(waitForSends: false),
      );
      file.ready.complete();
      await waitFor(tester, () => controller.pendingSubmissions.value.isEmpty);
      expect(backend.sent, isEmpty);
      expect(find.text('photo.png'), findsOneWidget);
      controller.cancelWorkspaceShutdown();
    });

    genericTestWidgets('a saved choice to compress applies without asking', (
      tester,
    ) async {
      final (backend, changes) = await stage(tester, preferences: automatic);
      await send(tester, asks: false);
      expect(find.text('Compress this image?'), findsNothing);
      await untilSent(tester, backend);
      expect(backend.sent.single.name, 'photo.jpg');
      expect(changes, isEmpty);
    });
  });
}
