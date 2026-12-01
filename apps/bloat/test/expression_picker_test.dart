import 'dart:async';
import 'dart:convert';

import 'package:bloat/app/desktop_shell.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/picker_recents.dart';
import 'package:bloat/core/sticker_backend.dart';
import 'package:bloat/core/workspace.dart';
import 'package:bloat/features/composer/expression_picker.dart';
import 'package:bloat/features/timeline/reaction_picker.dart';
import 'package:flutter/foundation.dart'
    show debugDefaultTargetPlatformOverride;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'chat_controller_test.dart' show firstRoom, secondRoom;
import 'concurrent_threads_test.dart' show PaneBackend;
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

class _StickerBackend extends _EmojiBackend with _StickerSupport {}

class _StickerPane extends PaneBackend with _StickerSupport {
  @override
  Future<_StickerPane> createTimelineView() async => _StickerPane();
}

mixin _StickerSupport implements StickerBackend {
  final sent = <(String, String, String, String, String?)>[];
  Completer<void>? sending;
  StickerCatalogChoice? catalog;
  int reads = 0;
  int thumbnails = 0;

  @override
  Future<StickerCatalogChoice> stickerPacks(String roomId) async {
    reads++;
    return catalog ??
        (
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
  }

  @override
  Future<Uint8List?> stickerThumbnail(String roomId, String url) async {
    thumbnails++;
    return null;
  }

  @override
  Future<void> sendSticker(
    String roomId,
    String packId,
    String shortcode, {
    required String expectedUrl,
    String? threadRootId,
  }) async {
    await sending?.future;
    sent.add((roomId, packId, shortcode, expectedUrl, threadRootId));
  }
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

      const cat = (pack: 'pack-cats', shortcode: 'wave', url: null);
      const dog = (pack: 'pack-dogs', shortcode: 'zoom', url: null);
      recents = recents.useSticker(cat).useSticker(dog).useSticker(cat);
      expect(recents.stickers, [cat, dog]);
    });

    test('recent reactions keep emoji only, newest first, ten at most', () {
      for (final emoji in [
        '👍',
        '❤️',
        '🇺🇸',
        '🏴󠁧󠁢󠁳󠁣󠁴󠁿',
        '1️⃣',
        '#️⃣',
        '👩🏽‍💻',
        '©️',
      ]) {
        expect(PickerRecents.isEmojiReaction(emoji), isTrue, reason: emoji);
      }
      for (final text in ['', 'lol', '+1', '1', '👍 yes', 'mxc://a/b', '好']) {
        expect(PickerRecents.isEmojiReaction(text), isFalse, reason: text);
      }
      var recents = const PickerRecents(emoji: ['😀']);
      for (final emoji in ['🚀', '🙏', '😭', '🔥', '💯', '🤔', '🙌', '😅']) {
        recents = recents.useReaction(emoji);
      }
      recents = recents.useReaction('lol').useReaction('🌮').useReaction('🍕');
      recents = recents.useReaction('🙏');
      expect(recents.reactions, [
        '🙏',
        '🍕',
        '🌮',
        '😅',
        '🙌',
        '🤔',
        '💯',
        '🔥',
        '😭',
        '🚀',
      ]);
      expect(recents.useReaction('🙏'), same(recents));
      // Composer emoji and stickers keep the reactions, and the reverse.
      expect(recents.useEmoji('🎉').reactions, recents.reactions);
      expect(recents.useEmoji('🎉').emoji, ['🎉', '😀']);
      expect(
        recents.useSticker((pack: 'p', shortcode: 's', url: null)).reactions,
        recents.reactions,
      );

      // The quick row leads with recent reactions and fills from the
      // defaults it has not already shown.
      expect(quickReactions(const []), quickMessageReactions.keys.toList());
      expect(quickReactions(const ['🚀', '👀']), [
        '🚀',
        '👀',
        '👍',
        '❤️',
        '😂',
        '🎉',
        '✅',
      ]);
      expect(quickReactions(recents.reactions), recents.reactions);
      expect(quickReactions(recents.reactions), hasLength(maxQuickReactions));
    });

    test('saved recents round-trip and drop unreadable entries', () {
      final saved = const WorkspaceSnapshot(
        recents: PickerRecents(
          emoji: ['😀', '👍🏽'],
          stickers: [(pack: '["user"]', shortcode: 'wave', url: null)],
          reactions: ['🚀', '❤️'],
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
          'reactions': ['🚀', 'lol', 4, '🚀', 'mxc://test/emoji', '❤️'],
          'stickers': [
            {'pack': 'p', 'shortcode': 's'},
            {'pack': 'p'},
            {'pack': 'p', 'shortcode': 's', 'url': 'mxc://test/old'},
            {'pack': 'p', 'shortcode': 'bad', 'url': 3},
            'junk',
            {'pack': '', 'shortcode': 's'},
            {'pack': 'p', 'shortcode': 's'},
          ],
        }),
        const PickerRecents(
          emoji: ['😀', '🎉'],
          stickers: [(pack: 'p', shortcode: 's', url: null)],
          reactions: ['🚀', '❤️'],
        ),
      );
      final many = PickerRecents.fromJson({
        'reactions': [
          '🚀',
          '😀',
          '😂',
          '🎉',
          '🔥',
          '🙏',
          '💯',
          '🤔',
          '🙌',
          '😅',
        ].followedBy(['👍', '❤️', '👀', '✅', '🌮', '🍕']).toList(),
      });
      expect(many.reactions, hasLength(PickerRecents.maxReactions));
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
      expect(backend.sent, [
        (firstRoom.id, 'pack-dogs', 'zoom', 'mxc://test/zoom', null),
      ]);
      expect(find.byKey(const ValueKey('sticker-browser')), findsNothing);
      expect(owner.pickerRecents.stickers, [
        (pack: 'pack-dogs', shortcode: 'zoom', url: 'mxc://test/zoom'),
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

  testWidgets(
    'a thread picker sends the selected media to that thread and shares its recent',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1440, 900);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      await tester.runAsync(() => loadReactionEmoji(rootBundle));
      final backend = _StickerPane();
      final owner = ChatController(backend)..start();
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await settleController(tester, owner.dispose());
      });
      await owner.selectRoom(firstRoom);
      backend.publish(owner, 'Room message');
      await owner.openThread(firstRoom, r'$root');
      final pane = owner.threadPanel.value!;
      final threadBackend = pane.backend as _StickerPane;
      threadBackend.publish(pane, 'Thread reply');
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
      await tester.tap(
        find.descendant(
          of: find.byKey(const ValueKey('thread-panel')),
          matching: find.byKey(_smiley),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Stickers'));
      await tester.pumpAndSettle();
      await tester.tap(find.bySemanticsLabel('Send sticker: Waving cat'));
      await tester.pumpAndSettle();
      expect(backend.sent, isEmpty);
      expect(threadBackend.sent, [
        (firstRoom.id, 'pack-cats', 'wave', 'mxc://test/wave', r'$root'),
      ]);
      expect(owner.pickerRecents.stickers, [
        (pack: 'pack-cats', shortcode: 'wave', url: 'mxc://test/wave'),
      ]);
    },
  );

  testWidgets(
    'failed sends release the picker for a retry and record the successful send once',
    (tester) async {
      final backend = _StickerBackend()..sending = Completer<void>();
      final owner = await _showComposer(tester, backend);
      await _openPicker(tester);
      await tester.tap(find.text('Stickers'));
      await tester.pumpAndSettle();
      final tile = find.bySemanticsLabel('Send sticker: Waving cat');
      await tester.tap(tile);
      backend.sending!.completeError(const ChatFailure('Could not queue'));
      await tester.pumpAndSettle();
      expect(find.text('Could not queue'), findsOneWidget);
      expect(owner.pickerRecents.isEmpty, isTrue);
      backend.sending = null;
      await tester.tap(tile);
      await tester.pumpAndSettle();
      expect(backend.sent, hasLength(1));
      expect(owner.pickerRecents.stickers, hasLength(1));
    },
  );

  testWidgets(
    'Done uses the final IME text and ignores a query with no matches',
    (tester) async {
      await _showComposer(tester, _EmojiBackend());
      await _openPicker(tester);
      final search = find.byKey(const ValueKey('emoji-search'));
      for (final query in ['xyzzynone', 'party popper']) {
        await tester.showKeyboard(search);
        tester.testTextInput.updateEditingValue(
          TextEditingValue(
            text: query,
            selection: TextSelection.collapsed(offset: query.length),
          ),
        );
        await tester.testTextInput.receiveAction(TextInputAction.done);
        await tester.pumpAndSettle();
      }
      expect(_text(tester).text, '🎉');
    },
  );

  testWidgets('reaction search also submits the latest keyboard text', (
    tester,
  ) async {
    await tester.runAsync(() => loadReactionEmoji(rootBundle));
    String? chosen;
    await tester.pumpWidget(
      BloatApplication(
        home: Builder(
          builder: (context) => CupertinoButton(
            onPressed: () async {
              chosen = await showBloatDialog<String>(
                context: context,
                builder: (_) => const ReactionPicker(selected: {}),
              );
            },
            child: const Text('Open reactions'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open reactions'));
    await tester.pumpAndSettle();
    await tester.showKeyboard(find.byType(BloatTextField));
    tester.testTextInput.updateEditingValue(
      const TextEditingValue(text: 'party popper'),
    );
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(chosen, '🎉');
  });

  testWidgets(
    'rejected emoji insertion preserves the draft and recent history',
    (tester) async {
      final owner = await _showComposer(tester, _EmojiBackend());
      final full = 'a' * maxDraftBytes;
      _text(tester).value = TextEditingValue(
        text: full,
        selection: TextSelection.collapsed(offset: full.length),
      );
      await tester.pump();
      await _openPicker(tester);
      await tester.tap(find.byKey(const ValueKey('emoji-😀')));
      await tester.pumpAndSettle();
      expect(owner.draftFor(firstRoom.id), full);
      expect(owner.pickerRecents.isEmpty, isTrue);
      expect(find.textContaining('The draft is full'), findsOneWidget);
    },
  );

  testWidgets('alias search includes variants and survives switching tabs', (
    tester,
  ) async {
    final backend = _StickerBackend();
    await _showComposer(tester, backend);
    await _openPicker(tester);
    final query = find.byKey(const ValueKey('emoji-search'));
    await tester.enterText(query, ':thumbsup:');
    await tester.pumpAndSettle();
    expect(find.text('1 match'), findsOneWidget);
    await tester.tap(find.text('Show skin tones'));
    await tester.pumpAndSettle();
    expect(find.text('6 matches'), findsOneWidget);
    await tester.tap(find.text('Stickers'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('sticker-search')), 'cat');
    await tester.tap(find.text('Emoji'));
    await tester.pumpAndSettle();
    expect(tester.widget<BloatTextField>(query).controller!.text, ':thumbsup:');
    expect(find.text('6 matches'), findsOneWidget);
    await tester.enterText(query, 'thumbs up: medium skin tone');
    await tester.pumpAndSettle();
    final medium = find.byKey(const ValueKey('emoji-👍🏽'));
    final mediumLight = find.byKey(const ValueKey('emoji-👍🏼'));
    expect(
      tester.getCenter(medium).dx,
      lessThan(tester.getCenter(mediumLight).dx),
    );
    expect(find.byKey(const ValueKey('emoji-skin-tones')), findsNothing);
    await tester.tap(find.text('Stickers'));
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<BloatTextField>(find.byKey(const ValueKey('sticker-search')))
          .controller!
          .text,
      'cat',
    );
    expect(backend.reads, 1);
    expect(backend.thumbnails, 1);
  });

  testWidgets('a replaced sticker cannot take the place of a recent sticker', (
    tester,
  ) async {
    final backend = _StickerBackend();
    final owner = await _showComposer(tester, backend);
    await _openPicker(tester);
    await tester.tap(find.text('Stickers'));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('Send sticker: Waving cat'));
    await tester.pumpAndSettle();
    expect(owner.pickerRecents.stickers.single.url, 'mxc://test/wave');
    backend.catalog = (
      packs: const [
        StickerPackChoice(
          id: 'pack-cats',
          name: 'Cats',
          stickers: [
            StickerChoice(
              shortcode: 'wave',
              body: 'New sticker',
              url: 'mxc://test/new',
            ),
          ],
        ),
      ],
      notices: [],
    );
    await _openPicker(tester);
    expect(find.byKey(const ValueKey('sticker-group-recent')), findsNothing);
    expect(find.bySemanticsLabel('Send sticker: New sticker'), findsOneWidget);
  });

  testWidgets(
    'iPhone keyboard leaves usable emoji and sticker grids, filtering unavailable recent glyphs',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      tester.view.devicePixelRatio = 1;
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      const channel = MethodChannel('dev.slopbot.bloat/emoji');
      messenger.setMockMethodCallHandler(channel, (_) async => [0x1faea]);
      addTearDown(() {
        messenger.setMockMethodCallHandler(channel, null);
        tester.view.resetViewInsets();
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
        debugDefaultTargetPlatformOverride = null;
      });
      await tester.runAsync(() => loadReactionEmoji(rootBundle));
      final owner = ChatController(_StickerBackend())..useEmoji('🫪');
      for (final (size, keyboard) in [
        (const Size(390, 844), 300.0),
        (const Size(844, 390), 190.0),
      ]) {
        tester.view.physicalSize = size;
        tester.view.viewInsets = FakeViewPadding(bottom: keyboard);
        final lifetime = Completer<void>();
        await tester.pumpWidget(
          BloatApplication(
            home: Builder(
              builder: (context) => CupertinoButton(
                onPressed: () => showExpressionPicker(
                  context,
                  owner,
                  firstRoom.id,
                  isCurrent: () => true,
                  dismissed: lifetime.future,
                  onEmoji: (_) => true,
                ),
                child: const Text('Open picker'),
              ),
            ),
          ),
        );
        await tester.tap(find.text('Open picker'));
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('emoji-group-Recently used')),
          findsNothing,
        );
        expect(find.byKey(const ValueKey('emoji-🫪')), findsNothing);
        expect(find.byKey(const ValueKey('emoji-😀')), findsOneWidget);
        expect(
          tester.getSize(find.byKey(const ValueKey('emoji-grid'))).height,
          greaterThanOrEqualTo(40),
        );
        await tester.tap(find.text('Stickers'));
        await tester.pumpAndSettle();
        final grid = find.byKey(
          const ValueKey(('sticker-grid', 'pack:pack-cats', '')),
        );
        expect(tester.getSize(grid).height, greaterThanOrEqualTo(40));
        lifetime.complete();
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      }
      await settleController(tester, owner.dispose());
    },
  );
  test(
    'only the currently displayed thread can accept a picker choice',
    () async {
      final parent = ChatController(PaneBackend())..start();
      addTearDown(parent.dispose);
      await parent.selectRoom(firstRoom);
      await parent.openThread(firstRoom, r'$one');
      final pane = parent.threadPanel.value!;
      expect(pane.isCurrentComposer(firstRoom.id, r'$one'), isTrue);
      expect(parent.isCurrentComposer(firstRoom.id, null), isTrue);
      await parent.openThread(firstRoom, r'$two');
      expect(pane.isCurrentComposer(firstRoom.id, r'$one'), isFalse);
      expect(
        parent.threadPanel.value!.isCurrentComposer(firstRoom.id, r'$two'),
        isTrue,
      );
      await parent.selectRoom(secondRoom);
      expect(pane.isCurrentComposer(firstRoom.id, r'$two'), isFalse);
    },
  );
}
