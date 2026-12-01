import 'package:flutter/foundation.dart';

/// A sticker the user sent. New entries also retain the media URI so replacing
/// a named sticker in a pack cannot put the replacement into recent history.
typedef RecentSticker = ({String pack, String shortcode, String? url});

/// Emoji and stickers recently chosen in the composer, and emoji recently
/// added as reactions, most recent first.
///
/// These are a convenience: an unreadable entry is dropped instead of making
/// the saved workspace unreadable, and entries over the bounds are not kept.
@immutable
class PickerRecents {
  const PickerRecents({
    this.emoji = const [],
    this.stickers = const [],
    this.reactions = const [],
  });

  static const maxEmoji = 30;
  static const maxStickers = 16;

  /// As many as the quick reaction row shows.
  static const maxReactions = 10;
  // A long ZWJ sequence such as a kiss with two skin tones is 15 code units.
  static const maxGlyphLength = 64;
  static const maxPackIdLength = 2048;
  static const maxShortcodeLength = 256;

  final List<String> emoji;
  final List<RecentSticker> stickers;
  final List<String> reactions;

  bool get isEmpty => emoji.isEmpty && stickers.isEmpty && reactions.isEmpty;

  static bool _glyphFits(String glyph) =>
      glyph.isNotEmpty && glyph.length <= maxGlyphLength;

  /// Symbols and pictographs that emoji are drawn from, including flags'
  /// regional indicators and skin tones.
  static bool _pictograph(int rune) =>
      rune == 0xa9 ||
      rune == 0xae ||
      rune == 0x203c ||
      rune == 0x2049 ||
      (rune >= 0x2100 && rune <= 0x2bff) ||
      rune == 0x3030 ||
      rune == 0x303d ||
      rune == 0x3297 ||
      rune == 0x3299 ||
      (rune >= 0x1f000 && rune <= 0x1faff);

  /// Whether a reaction key is emoji, which the quick row can show. Text
  /// and image reactions are not kept.
  static bool isEmojiReaction(String key) {
    if (!_glyphFits(key)) return false;
    final runes = key.runes.toList(growable: false);
    var pictograph = false;
    for (final (index, rune) in runes.indexed) {
      final next = index + 1 < runes.length ? runes[index + 1] : null;
      if (_pictograph(rune) || rune == 0x20e3) {
        pictograph = true;
      } else if (rune == 0x200d ||
          rune == 0xfe0f ||
          (rune >= 0xe0020 && rune <= 0xe007f)) {
        // Joiners, emoji presentation and subdivision flag tags.
      } else if ((rune == 0x23 ||
              rune == 0x2a ||
              (rune >= 0x30 && rune <= 0x39)) &&
          (next == 0xfe0f || next == 0x20e3)) {
        // The digit, # or * of a keycap.
      } else {
        return false;
      }
    }
    return pictograph;
  }

  static bool _stickerFits(RecentSticker sticker) =>
      sticker.pack.isNotEmpty &&
      sticker.pack.length <= maxPackIdLength &&
      sticker.shortcode.isNotEmpty &&
      sticker.shortcode.length <= maxShortcodeLength &&
      (sticker.url == null ||
          (sticker.url!.isNotEmpty && sticker.url!.length <= 4096));

  PickerRecents useEmoji(String glyph) {
    if (!_glyphFits(glyph)) return this;
    if (emoji.firstOrNull == glyph) return this;
    return PickerRecents(
      emoji: List.unmodifiable(
        [glyph, ...emoji.where((e) => e != glyph)].take(maxEmoji),
      ),
      stickers: stickers,
      reactions: reactions,
    );
  }

  PickerRecents useReaction(String key) {
    if (!isEmojiReaction(key) || reactions.firstOrNull == key) return this;
    return PickerRecents(
      emoji: emoji,
      stickers: stickers,
      reactions: List.unmodifiable(
        [key, ...reactions.where((r) => r != key)].take(maxReactions),
      ),
    );
  }

  PickerRecents useSticker(RecentSticker sticker) {
    if (!_stickerFits(sticker)) return this;
    if (stickers.firstOrNull == sticker) return this;
    return PickerRecents(
      emoji: emoji,
      stickers: List.unmodifiable(
        [
          sticker,
          ...stickers.where(
            (s) => s.pack != sticker.pack || s.shortcode != sticker.shortcode,
          ),
        ].take(maxStickers),
      ),
      reactions: reactions,
    );
  }

  Map<String, Object?> toJson() => {
    'emoji': emoji,
    'stickers': [
      for (final sticker in stickers)
        {
          'pack': sticker.pack,
          'shortcode': sticker.shortcode,
          'url': ?sticker.url,
        },
    ],
    'reactions': reactions,
  };

  factory PickerRecents.fromJson(Object? value) {
    if (value is! Map) return const PickerRecents();
    final emoji = <String>[];
    if (value['emoji'] case final List<Object?> saved) {
      for (final glyph in saved) {
        if (emoji.length == maxEmoji) break;
        if (glyph is String && _glyphFits(glyph) && !emoji.contains(glyph)) {
          emoji.add(glyph);
        }
      }
    }
    final stickers = <RecentSticker>[];
    final seen = <(String, String)>{};
    if (value['stickers'] case final List<Object?> saved) {
      for (final entry in saved) {
        if (stickers.length == maxStickers) break;
        if (entry case {
          'pack': final String pack,
          'shortcode': final String shortcode,
        }) {
          final url = entry['url'];
          if (url != null && url is! String) continue;
          final sticker = (
            pack: pack,
            shortcode: shortcode,
            url: url as String?,
          );
          if (_stickerFits(sticker) && seen.add((pack, shortcode))) {
            stickers.add(sticker);
          }
        }
      }
    }
    final reactions = <String>[];
    if (value['reactions'] case final List<Object?> saved) {
      for (final key in saved) {
        if (reactions.length == maxReactions) break;
        if (key is String && isEmojiReaction(key) && !reactions.contains(key)) {
          reactions.add(key);
        }
      }
    }
    return PickerRecents(
      emoji: List.unmodifiable(emoji),
      stickers: List.unmodifiable(stickers),
      reactions: List.unmodifiable(reactions),
    );
  }

  @override
  bool operator ==(Object other) =>
      other is PickerRecents &&
      listEquals(other.emoji, emoji) &&
      listEquals(other.stickers, stickers) &&
      listEquals(other.reactions, reactions);

  @override
  int get hashCode => Object.hash(
    Object.hashAll(emoji),
    Object.hashAll(stickers),
    Object.hashAll(reactions),
  );
}
