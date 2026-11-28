import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:bloat/app/desktop_shell.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/conversation_tools_backend.dart';
import 'package:bloat/core/media_backend.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/sticker_backend.dart';
import 'package:bloat/features/composer/expression_picker.dart';
import 'package:bloat/features/media/attachment_view.dart';
import 'package:bloat/features/media/image_viewer.dart';
import 'package:bloat/features/timeline/reaction_picker.dart'
    show loadReactionEmoji;
import 'package:flutter/services.dart' show rootBundle;
import 'package:flutter_test/flutter_test.dart';

import 'chat_controller_test.dart' show firstRoom, secondRoom;
import 'message_actions_controller_test.dart' show ActionBackend;
import 'thread_panes_test.dart' show settleController;

const _cat = StickerChoice(
  shortcode: 'wave',
  body: 'Cat',
  url: 'mxc://test/cat',
);

class _Stickers extends ActionBackend
    implements StickerBackend, MessageForwardingBackend {
  final sent = <(String, String, String, String, String?)>[];
  List<StickerChoice> stickers = [_cat];
  final previews = <String>[];
  Map<String, Uint8List> thumbnails = const {};
  int catalogReads = 0;

  @override
  Stream<TimelineBatch> watchTimeline(String roomId, int subscriptionId) =>
      Stream.value(
        TimelineBatch(
          subscriptionId: subscriptionId,
          sequence: 0,
          messages: const [],
        ),
      );
  @override
  Future<StickerCatalogChoice> stickerPacks(String roomId) async {
    catalogReads++;
    return (
      packs: [
        StickerPackChoice(id: 'animals', name: 'Animals', stickers: stickers),
      ],
      notices: const <String>[],
    );
  }

  @override
  Future<Uint8List?> stickerThumbnail(String roomId, String url) async {
    previews.add(url);
    return thumbnails[url];
  }

  @override
  Future<void> sendSticker(
    String roomId,
    String packId,
    String shortcode, {
    required String expectedUrl,
    String? threadRootId,
  }) async {
    await gate?.future;
    sent.add((roomId, packId, shortcode, expectedUrl, threadRootId));
  }

  @override
  Future<void> forwardMessage(
    String roomId,
    String row,
    String destination,
  ) async {}
}

Future<ChatController> _open(WidgetTester tester, _Stickers backend) async {
  await tester.runAsync(() => loadReactionEmoji(rootBundle));
  final owner = ChatController(backend)..start();
  addTearDown(() async {
    await tester.pumpWidget(const SizedBox.shrink());
    await settleController(tester, owner.dispose());
  });
  await owner.selectRoom(firstRoom);
  await tester.pumpWidget(
    BloatApplication(
      home: DesktopShell(
        controller: owner,
        onLogout: () async {},
        onToggleTheme: () {},
      ),
    ),
  );
  await tester.pumpAndSettle();
  await tester.tap(find.byKey(const ValueKey('composer-stickers')));
  await tester.pumpAndSettle();
  expect(backend.catalogReads, 0);
  await tester.tap(find.text('Stickers'));
  await tester.pumpAndSettle();
  return owner;
}

class _Media implements MediaBackend {
  int originals = 0;
  @override
  Future<Uint8List> downloadAttachment(String room, String id) async {
    originals++;
    return _png;
  }

  @override
  Future<void> sendAttachment(
    String roomId,
    String name,
    String mime,
    Uint8List bytes, {
    String? caption,
  }) async {}
}

final _png = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGNgZGL+DwABFAEG1rmmRQAAAABJRU5ErkJggg==',
);

class _Thumbnails extends _Media implements ImageThumbnailBackend {
  _Thumbnails(this.bytes);
  final Uint8List? bytes;
  final requests = <(String, String, String)>[];
  @override
  Future<Uint8List?> replyImageThumbnail(
    String room,
    String row,
    String revision,
  ) async {
    requests.add((room, row, revision));
    return bytes;
  }
}

ChatMessage _sticker({
  String? eventId = r'$cat',
  int size = 17 * 1024 * 1024,
}) => ChatMessage(
  id: 'row',
  eventId: eventId,
  body: 'Cat',
  senderId: '@a:test',
  senderName: 'A',
  timestamp: DateTime(2026),
  kind: MessageKind.sticker,
  attachment: Attachment(
    name: 'cat.png',
    mime: 'image/png',
    size: size,
    image: true,
    encrypted: false,
    contentRevision: 'rev',
  ),
);

Future<void> _inline(WidgetTester tester, _Media backend) async {
  await tester.pumpWidget(
    BloatApplication(
      home: attachmentViewFor(
        backend,
        firstRoom.id,
        _sticker(),
        autoPreview: true,
      )!,
    ),
  );
  if (backend is _Thumbnails && backend.bytes != null) {
    // ImageDescriptor.encoded completes on the engine's real async clock.
    for (var i = 0; i < 100 && find.byType(Image).evaluate().isEmpty; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump();
    }
  }
  await tester.pumpAndSettle();
}

void main() {
  testWidgets(
    'a 500-sticker pack loads visible previews and reuses them after a search',
    (tester) async {
      final backend = _Stickers()
        ..stickers = [
          for (var i = 0; i < 500; i++)
            StickerChoice(
              shortcode: 's$i',
              body: 'Sticker $i',
              url: 'mxc://test/$i',
            ),
        ];
      await _open(tester, backend);
      final initial = backend.previews.length;
      expect(initial, inExclusiveRange(0, 100));
      final search = find.byKey(const ValueKey('sticker-search'));
      await tester.enterText(search, 'Sticker 499');
      await tester.pumpAndSettle();
      expect(
        find.bySemanticsLabel('Send sticker: Sticker 499'),
        findsOneWidget,
      );
      expect(backend.previews.last, 'mxc://test/499');
      await tester.enterText(search, '');
      await tester.pumpAndSettle();
      expect(backend.previews.length, initial + 1);
      expect(backend.catalogReads, 1);
    },
  );

  testWidgets(
    'sticker tiles fit previews in both directions and reject oversized dimensions',
    (tester) async {
      final backend = _Stickers()
        ..stickers = const [
          StickerChoice(shortcode: 'tall', body: 'Tall', url: 'mxc://test/t'),
          StickerChoice(shortcode: 'strip', body: 'Strip', url: 'mxc://test/s'),
        ]
        ..thumbnails = {
          // Grayscale PNGs: 100 x 400, and a one-pixel strip 8,193 wide.
          'mxc://test/t': base64Decode(
            'iVBORw0KGgoAAAANSUhEUgAAAGQAAAGQCAAAAAB9/ZozAAAApElEQVR42u3NMQEAAAwCIKMb3Qx7dkEB0geRSCQSiUQikUgkEolEIpFIJBKJRCKRSCQSiUQikUgkEolEIpFIJBKJRCKRSCQSiUQikUgkEolEIpFIJBKJRCKRSCQSiUQikUgkEolEIpFIJBKJRCKRSCQSiUQikUgkEolEIpFIJBKJRCKRSCQSiUQikUgkEolEIpFIJBKJRCKRSCQSiUQikUgkkrsB5zokk4B6/iAAAAAASUVORK5CYII=',
          ),
          'mxc://test/s': base64Decode(
            'iVBORw0KGgoAAAANSUhEUgAAIAEAAAABCAAAAAC84hSCAAAAH0lEQVR4nO3BAQ0AAADCoPdPbQ43oAAAAAAAAACAfwMgAgABp80LZwAAAABJRU5ErkJggg==',
          ),
        };
      await _open(tester, backend);
      Finder inTile(String body, Finder matching) => find.descendant(
        of: find.bySemanticsLabel('Send sticker: $body'),
        matching: matching,
      );
      RawImage? decoded() {
        final images = inTile('Tall', find.byType(RawImage));
        if (images.evaluate().isEmpty) return null;
        final image = tester.widget<RawImage>(images.first);
        return image.image == null ? null : image;
      }

      bool rejected() => inTile(
        'Strip',
        find.byIcon(CupertinoIcons.photo),
      ).evaluate().isNotEmpty;
      // Image decoding completes on the engine's real async clock.
      for (var i = 0; i < 200 && (decoded() == null || !rejected()); i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump();
      }
      final image = decoded()!.image!;
      expect((image.width, image.height), (40, 160));
      expect(inTile('Tall', find.byIcon(CupertinoIcons.photo)), findsNothing);
      expect(rejected(), isTrue);
      expect(inTile('Strip', find.byType(RawImage)), findsNothing);
      expect(backend.previews, containsAll(['mxc://test/t', 'mxc://test/s']));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'the iPhone landscape picker keeps close and sticker search accessible',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(844, 390);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final controller = ChatController(_Stickers());
      addTearDown(controller.dispose);
      final lifetime = Completer<void>();
      await tester.pumpWidget(
        BloatApplication(
          home: Builder(
            builder: (context) => CupertinoButton(
              onPressed: () => showExpressionPicker(
                context,
                controller,
                firstRoom.id,
                initialTab: ExpressionTab.stickers,
                onEmoji: (_) => false,
                isCurrent: () => true,
                dismissed: lifetime.future,
              ),
              child: const Text('Open'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
      expect(tester.testTextInput.isVisible, isFalse);
      await tester.enterText(
        find.byKey(const ValueKey('sticker-search')),
        'Cat',
      );
      await tester.pumpAndSettle();
      expect(find.bySemanticsLabel('Send sticker: Cat'), findsWidgets);
      await tester.tap(find.text('Close'));
      await tester.pumpAndSettle();
      expect(find.byType(ExpressionPicker), findsNothing);
      lifetime.complete();
    },
    variant: TargetPlatformVariant.only(TargetPlatform.iOS),
  );

  testWidgets(
    'notification navigation cancels an open picker and rejects a stale tile callback',
    (tester) async {
      final backend = _Stickers();
      final owner = await _open(tester, backend);
      final button = tester.widget<CupertinoButton>(
        find
            .descendant(
              of: find.bySemanticsLabel('Send sticker: Cat'),
              matching: find.byType(CupertinoButton),
            )
            .first,
      );
      await owner.showNotificationMessage(secondRoom, r'$notification');
      button.onPressed!();
      await tester.pumpAndSettle();
      expect(owner.selection.value?.id, secondRoom.id);
      expect(find.byType(ExpressionPicker), findsNothing);
      expect(backend.sent, isEmpty);
      expect(owner.draftFor(firstRoom.id), isEmpty);
      expect(owner.draftFor(secondRoom.id), isEmpty);
      expect(owner.pickerRecents.isEmpty, isTrue);
    },
  );

  testWidgets(
    'a sticker send locks tab switching, sends the selected media and dismisses only its own route',
    (tester) async {
      final backend = _Stickers()..gate = Completer<void>();
      await _open(tester, backend);
      await tester.tap(find.bySemanticsLabel('Send sticker: Cat'));
      await tester.tap(find.text('Emoji'));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('sticker-browser')), findsOneWidget);
      final alert = showBloatDialog<void>(
        context: tester.element(find.byType(ExpressionPicker)),
        builder: (_) => const CupertinoAlertDialog(title: Text('Other dialog')),
      );
      await tester.pumpAndSettle();
      backend.gate!.complete();
      await tester.pumpAndSettle();
      expect(backend.sent, [(firstRoom.id, 'animals', 'wave', _cat.url, null)]);
      expect(find.text('Other dialog'), findsOneWidget);
      expect(find.byType(ExpressionPicker, skipOffstage: false), findsNothing);
      Navigator.of(tester.element(find.text('Other dialog'))).pop();
      await alert;
    },
  );

  test('a sent sticker can be forwarded and a pending sticker waits for an event ID', () async {
    final owner = ChatController(_Stickers());
    addTearDown(owner.dispose);
    expect(owner.canForwardMessage(_sticker()), isTrue);
    expect(owner.canForwardMessage(_sticker(eventId: null)), isFalse);
  });

  testWidgets(
    'a large sticker without a thumbnail falls back to the file controls',
    (tester) async {
      for (final backend in [_Media(), _Thumbnails(null)]) {
        await _inline(tester, backend);
        expect(find.byType(BloatActivityIndicator), findsNothing);
        expect(find.text('Save…'), findsOneWidget);
        expect(backend.originals, 0);
        if (backend is _Thumbnails) {
          expect(backend.requests, [(firstRoom.id, 'row', 'rev')]);
        }
        await tester.pumpWidget(const SizedBox.shrink());
      }
    },
  );

  testWidgets(
    'a large sticker displays and opens its thumbnail without downloading the original',
    (tester) async {
      final backend = _Thumbnails(_png);
      await _inline(tester, backend);
      await tester.tap(find.bySemanticsLabel('Sticker: cat.png').first);
      await tester.pumpAndSettle();
      final viewer = tester.widget<ImageViewer>(find.byType(ImageViewer));
      expect(viewer.bytes, _png);
      expect(backend.originals, 0);
      expect(backend.requests, [(firstRoom.id, 'row', 'rev')]);
    },
  );
}
