import 'dart:isolate';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:image/image.dart' as img;

/// The longest side of a compressed image, in pixels.
const compressedImageMaxEdge = 2048;

/// JPEG quality of a compressed photo.
const compressedImageQuality = 85;

/// Larger files are sent as they are rather than decoded in memory.
const compressibleImageMaxBytes = 64 * 1024 * 1024;

/// Still image types Flutter can decode on at least one platform. GIFs and
/// SVGs are left alone: compressing would drop animation or vector detail.
const _compressibleTypes = {
  'image/jpeg',
  'image/jpg',
  'image/png',
  'image/webp',
  'image/heic',
  'image/heif',
  'image/bmp',
};

bool canCompressImage(String mime, int size) =>
    size > 0 &&
    size <= compressibleImageMaxBytes &&
    _compressibleTypes.contains(mime.toLowerCase());

class CompressedImage {
  const CompressedImage(this.name, this.mime, this.bytes);
  final String name, mime;
  final Uint8List bytes;
}

/// Scales the image to fit [maxEdge] and re-encodes it: JPEG for opaque
/// images, PNG when any pixel is transparent. Re-encoding drops the
/// original's metadata, such as location. Returns null when the image cannot
/// be decoded, is animated, or the result would not be smaller. Sending the
/// original in that case requires separate consent.
Future<CompressedImage?> compressImage(
  Uint8List bytes,
  String name, {
  int maxEdge = compressedImageMaxEdge,
  int quality = compressedImageQuality,
}) async {
  ui.Codec? codec;
  ui.Image? image;
  try {
    final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
    codec = await ui.instantiateImageCodecWithSize(
      buffer,
      // One side given keeps the aspect ratio. The decoder has already applied
      // any EXIF rotation to these sizes.
      getTargetSize: (width, height) => width <= maxEdge && height <= maxEdge
          ? ui.TargetImageSize()
          : width >= height
          ? ui.TargetImageSize(width: maxEdge)
          : ui.TargetImageSize(height: maxEdge),
    );
    if (codec.frameCount != 1) return null;
    image = (await codec.getNextFrame()).image;
    final width = image.width, height = image.height;
    // The PNG encoder expects RGB channels independent of alpha.
    final rgba = await image.toByteData(
      format: ui.ImageByteFormat.rawStraightRgba,
    );
    if (rgba == null) return null;
    final pixels = rgba.buffer.asUint8List(
      rgba.offsetInBytes,
      rgba.lengthInBytes,
    );
    final encoded = await Isolate.run(
      () => _encode(pixels, width, height, quality),
    );
    if (encoded.bytes.length >= bytes.length) return null;
    return CompressedImage(
      _renamed(name, encoded.png ? 'png' : 'jpg'),
      encoded.png ? 'image/png' : 'image/jpeg',
      encoded.bytes,
    );
  } catch (_) {
    return null;
  } finally {
    image?.dispose();
    codec?.dispose();
  }
}

({Uint8List bytes, bool png}) _encode(
  Uint8List rgba,
  int width,
  int height,
  int quality,
) {
  var transparent = false;
  for (var i = 3; i < rgba.length; i += 4) {
    if (rgba[i] != 255) {
      transparent = true;
      break;
    }
  }
  final image = img.Image.fromBytes(
    width: width,
    height: height,
    bytes: rgba.buffer,
    bytesOffset: rgba.offsetInBytes,
    numChannels: 4,
    order: img.ChannelOrder.rgba,
  );
  return transparent
      ? (bytes: img.encodePng(image), png: true)
      : (
          bytes: img.encodeJpg(
            image,
            quality: quality,
            chroma: img.JpegChroma.yuv420,
          ),
          png: false,
        );
}

String _renamed(String name, String extension) {
  final dot = name.lastIndexOf('.');
  final stem = dot > 0 ? name.substring(0, dot) : name;
  return '${stem.isEmpty ? 'image' : stem}.$extension';
}
