import 'dart:convert';

import 'package:bloat/app/desktop_shell.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/picker_recents.dart';
import 'package:bloat/core/sticker_backend.dart';
import 'package:bloat/core/workspace.dart';
import 'package:bloat/features/timeline/reaction_picker.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'chat_controller_test.dart' show firstRoom;
import 'message_actions_controller_test.dart' show ActionBackend, actionMessage;
import 'thread_panes_test.dart' show settleController;

class _EmojiBackend extends ActionBackend {
  @override
  Stream<TimelineBatch> watchTimeline(String roomId, int subscriptionId) =>
      Stream.value(
        TimelineBatch(
          subscriptionId: subscriptionId,
          sequence: 0,
          messages: const [],
        ),
      );
}

class _StickerBackend extends _EmojiBackend implements StickerBackend {
  final sent = <(String, String, String)>[];

  @override
  Future<StickerCatalogChoice> stickerPacks(String roomId) async => (
    packs: const [
      StickerPackChoice(
        id: 'pack-cats',
        name: 'Cats',
        stickers: [
          StickerChoice(
            shortcode: 'wave',
            body: 'Waving cat',
            url: 'mxc://test/wave',
          ),
        ],
      ),
      StickerPackChoice(
        id: 'pack-dogs',
        name: 'Dogs',
        stickers: [
          StickerChoice(
            shortcode: 'zoom',
            body: 'Zoomies',
            url: 'mxc://test/zoom',
          ),
        ],
      ),
    ],
    notices: const <String>[],
  );

  @override
  Future<Uint8List?> stickerThumbnail(String roomId, String url) async => null;

  @override
  Future<void> sendSticker(
    String roomId,
    String packId,
    String shortcode, {
    String? threadRootId,
  }) async => sent.add((roomId, packId, shortcode));
}

const _smiley = ValueKey('composer-stickers');
const _input = ValueKey('message-input');

Future<ChatController> _showComposer(
  WidgetTester tester,
  ActionBackend backend,
) async {
  // Parse the bundled catalog in real time once; the picker then reads the
  // asset bundle's cached copy under the test clock.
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
  return owner;
}

TextEditingController _text(WidgetTester tester) =>
    tester.widget<BloatTextField>(find.byKey(_input)).controller!;

Future<void> _openPicker(WidgetTester tester) async {
  await tester.tap(find.byKey(_smiley));
  await tester.pumpAndSettle();
}

void main() {
  group('picker recents', () {
    test('move a reused entry to the front and keep a bounded list', () {
      var recents = const PickerRecents();
      for (var i = 0; i < PickerRecents.maxEmoji + 5; i++) {
        recents = recents.useEmoji('e$i');
      }
      expect(recents.emoji, hasLength(PickerRecents.maxEmoji));
      expect(recents.emoji.first, 'e${PickerRecents.maxEmoji + 4}');
      recents = recents.useEmoji('e10');
      expect(recents.emoji.first, 'e10');
      expect(recents.emoji.where((e) => e == 'e10'), hasLength(1));
      expect(recents.emoji, hasLength(PickerRecents.maxEmoji));
      // Unchanged choices do not produce a new snapshot to save.
      expect(recents.useEmoji('e10'), same(recents));
      expect(recents.useEmoji(''), same(recents));
      expect(recents.useEmoji('x' * 65), same(recents));

      const cat = (pack: 'pack-cats', shortcode: 'wave');
      const dog = (pack: 'pack-dogs', shortcode: 'zoom');
      recents = recents.useSticker(cat).useSticker(dog).useSticker(cat);
      expect(recents.stickers, [cat, dog]);
    });

    test('saved recents round-trip and drop unreadable entries', () {
      final saved = const WorkspaceSnapshot(
        recents: PickerRecents(
          emoji: ['😀', '👍🏽'],
          stickers: [(pack: '["user"]', shortcode: 'wave')],
        ),
      );
      final restored = WorkspaceSnapshot.fromJson(
        jsonDecode(jsonEncode(saved.toJson())) as Map<String, dynamic>,
      );
      expect(restored.recents, saved.recents);

      // A workspace written before recents existed has no key for them, and
      // an empty list is not written, so older files stay unchanged.
      expect(const WorkspaceSnapshot().toJson(), isNot(contains('recents')));
      expect(
        PickerRecents.fromJson({
          'emoji': ['😀', 3, '😀', '', 'x' * 65, '🎉'],
          'stickers': [
            {'pack': 'p', 'shortcode': 's'},
            {'pack': 'p'},
            'junk',
            {'pack': '', 'shortcode': 's'},
            {'pack': 'p', 'shortcode': 's'},
          ],
        }),
        const PickerRecents(
          emoji: ['😀', '🎉'],
          stickers: [(pack: 'p', shortcode: 's')],
        ),
      );
      expect(PickerRecents.fromJson('junk'), const PickerRecents());
    });
  });

  testWidgets('formatting leads the composer bar, away from the text', (
    tester,
  ) async {
    await _showComposer(tester, _EmojiBackend());
    final format = tester.getCenter(
      find.byKey(const ValueKey('composer-format')),
    );
    final smiley = tester.getCenter(find.byKey(_smiley));
    final input = tester.getTopLeft(find.byKey(_input));
    expect(format.dx, lessThan(smiley.dx));
    expect(smiley.dx, lessThan(input.dx));
  });

  testWidgets(
    'emoji insert at the cursor, Shift keeps the picker open, and recents lead',
    (tester) async {
      final owner = await _showComposer(tester, _EmojiBackend());
      await tester.enterText(find.byKey(_input), 'Hi there');
      _text(tester).selection = const TextSelection.collapsed(offset: 2);
      await tester.pump();

      await _openPicker(tester);
      // Without a sticker backend the picker offers emoji alone.
      expect(find.byKey(const ValueKey('expression-tabs')), findsNothing);
      expect(
        find.byKey(const ValueKey('emoji-group-Recently used')),
        findsNothing,
      );
      expect(find.text('Smileys & Emotion'), findsOneWidget);
      await tester.enterText(
        find.byKey(const ValueKey('emoji-search')),
        'party popper',
      );
      await tester.pumpAndSettle();
      expect(find.text('1 match'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('emoji-🎉')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('emoji-browser')), findsNothing);
      expect(_text(tester).text, 'Hi🎉 there');
      expect(_text(tester).selection, const TextSelection.collapsed(offset: 4));
      expect(owner.pickerRecents.emoji, ['🎉']);

      await _openPicker(tester);
      expect(find.text('Recently used'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('emoji-group-Flags')));
      await tester.pumpAndSettle();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.tap(find.byKey(const ValueKey('emoji-🏁')));
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('emoji-🚩')));
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('emoji-browser')), findsOneWidget);
      expect(_text(tester).text, 'Hi🎉🏁🚩 there');
      expect(owner.pickerRecents.emoji, ['🚩', '🏁', '🎉']);
      await tester.tap(find.text('Close'));
      await tester.pumpAndSettle();

      await _openPicker(tester);
      final recent = [
        for (final glyph in ['🚩', '🏁', '🎉'])
          tester.getCenter(find.byKey(ValueKey('emoji-$glyph'))).dx,
      ];
      expect(recent, orderedEquals([...recent]..sort()));
    },
  );

  testWidgets(
    'stickers send from their tab, which is remembered with recents',
    (tester) async {
      final backend = _StickerBackend();
      final owner = await _showComposer(tester, backend);
      await _openPicker(tester);
      expect(find.byKey(const ValueKey('expression-tabs')), findsOneWidget);
      expect(find.byKey(const ValueKey('emoji-browser')), findsOneWidget);
      await tester.tap(find.text('Stickers'));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('sticker-group-recent')), findsNothing);
      await tester.tap(
        find.byKey(const ValueKey('sticker-group-pack:pack-dogs')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.bySemanticsLabel('Send sticker: Zoomies'));
      await tester.pumpAndSettle();
      expect(backend.sent, [(firstRoom.id, 'pack-dogs', 'zoom')]);
      expect(find.byKey(const ValueKey('sticker-browser')), findsNothing);
      expect(owner.pickerRecents.stickers, [
        (pack: 'pack-dogs', shortcode: 'zoom'),
      ]);

      await _openPicker(tester);
      expect(find.byKey(const ValueKey('sticker-browser')), findsOneWidget);
      expect(
        find.byKey(const ValueKey('sticker-group-recent')),
        findsOneWidget,
      );
      // Recently used is selected, so the dog is offered without a pack.
      expect(find.bySemanticsLabel('Send sticker: Zoomies'), findsOneWidget);
      expect(find.bySemanticsLabel('Send sticker: Waving cat'), findsNothing);
    },
  );

  testWidgets('while replying, stickers explain why and emoji still insert', (
    tester,
  ) async {
    final backend = _StickerBackend();
    final owner = await _showComposer(tester, backend);
    owner.beginReply(firstRoom.id, actionMessage('target', body: 'Lunch?'));
    await tester.pumpAndSettle();
    expect(find.text('Replying to You'), findsOneWidget);

    await _openPicker(tester);
    await tester.tap(find.text('Stickers'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('stickers-unavailable')), findsOneWidget);
    expect(find.textContaining('cannot be sent as replies'), findsOneWidget);
    await tester.tap(find.text('Emoji'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('emoji-😀')));
    await tester.pumpAndSettle();
    expect(_text(tester).text, '😀');
    expect(backend.sent, isEmpty);
  });
}
