import 'package:flutter/foundation.dart';

/// A sticker the user sent. New entries also retain the media URI so replacing
/// a named sticker in a pack cannot put the replacement into recent history.
typedef RecentSticker = ({String pack, String shortcode, String? url});

/// Emoji and stickers recently chosen in the composer, most recent first.
///
/// These are a convenience: an unreadable entry is dropped instead of making
/// the saved workspace unreadable, and entries over the bounds are not kept.
@immutable
class PickerRecents {
  const PickerRecents({this.emoji = const [], this.stickers = const []});

  static const maxEmoji = 30;
  static const maxStickers = 16;
  // A long ZWJ sequence such as a kiss with two skin tones is 15 code units.
  static const maxGlyphLength = 64;
  static const maxPackIdLength = 2048;
  static const maxShortcodeLength = 256;

  final List<String> emoji;
  final List<RecentSticker> stickers;

  bool get isEmpty => emoji.isEmpty && stickers.isEmpty;

  static bool _glyphFits(String glyph) =>
      glyph.isNotEmpty && glyph.length <= maxGlyphLength;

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
    return PickerRecents(
      emoji: List.unmodifiable(emoji),
      stickers: List.unmodifiable(stickers),
    );
  }

  @override
  bool operator ==(Object other) =>
      other is PickerRecents &&
      listEquals(other.emoji, emoji) &&
      listEquals(other.stickers, stickers);

  @override
  int get hashCode =>
      Object.hash(Object.hashAll(emoji), Object.hashAll(stickers));
}
