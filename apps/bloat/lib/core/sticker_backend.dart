import 'dart:typed_data';

/// One sticker offered in a room. [url] identifies its preview to the backend.
class StickerChoice {
  const StickerChoice({
    required this.shortcode,
    required this.body,
    required this.url,
  });
  final String shortcode, body, url;
}

/// A named sticker pack. [id] is opaque and only meaningful to the backend.
class StickerPackChoice {
  const StickerPackChoice({
    required this.id,
    required this.name,
    required this.stickers,
  });
  final String id, name;
  final List<StickerChoice> stickers;
}

/// Image-pack stickers. The backend resolves packs from synced account data
/// and room state, and resolves a chosen sticker again before sending it.
/// The packs offered in a room. [notices] explain sources that could not be
/// read, such as an unreachable Element sticker widget.
typedef StickerCatalogChoice = ({
  List<StickerPackChoice> packs,
  List<String> notices,
});

abstract interface class StickerBackend {
  Future<StickerCatalogChoice> stickerPacks(String roomId);

  /// A small preview, or null when the sticker is no longer offered.
  Future<Uint8List?> stickerThumbnail(String roomId, String url);

  Future<void> sendSticker(
    String roomId,
    String packId,
    String shortcode, {
    required String expectedUrl,
    String? threadRootId,
  });
}
