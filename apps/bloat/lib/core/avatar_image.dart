import 'dart:typed_data';

import 'package:flutter/painting.dart';

/// Decodes untrusted image bytes to fit within [width] x [height], keeping the
/// aspect ratio. The encoded size and dimensions are inspected inside the
/// normal image-cache decode, before a bitmap is allocated, and an image over
/// the limits fails like any other undecodable image.
class BoundedImage extends ResizeImage {
  BoundedImage(Uint8List bytes, {required int width, required int height})
    : super(
        MemoryImage(bytes),
        width: width,
        height: height,
        policy: ResizeImagePolicy.fit,
      );

  static const maxEncodedBytes = 16 * 1024 * 1024;
  static const maxSide = 8192;
  static const maxPixels = 16777216;

  @override
  ImageStreamCompleter loadImage(
    ResizeImageKey key,
    ImageDecoderCallback decode,
  ) => super.loadImage(key, (buffer, {getTargetSize}) {
    if (buffer.length > maxEncodedBytes) {
      buffer.dispose();
      throw const FormatException('Image exceeds its size limit');
    }
    return decode(
      buffer,
      getTargetSize: (width, height) {
        if (width <= 0 ||
            height <= 0 ||
            width > maxSide ||
            height > maxSide ||
            width * height > maxPixels) {
          throw const FormatException('Image dimensions exceed their limit');
        }
        return getTargetSize!(width, height);
      },
    );
  });
}

/// An avatar fits a square of [size] pixels.
class AvatarImage extends BoundedImage {
  AvatarImage(super.bytes, int size) : super(width: size, height: size);
}
