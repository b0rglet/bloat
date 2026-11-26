import 'dart:typed_data';

import 'package:flutter/painting.dart';

/// Inspects encoded dimensions inside the normal image-cache decode.
class AvatarImage extends ResizeImage {
  AvatarImage(Uint8List bytes, int size)
    : super(
        MemoryImage(bytes),
        width: size,
        height: size,
        policy: ResizeImagePolicy.fit,
      );

  @override
  ImageStreamCompleter loadImage(
    ResizeImageKey key,
    ImageDecoderCallback decode,
  ) => super.loadImage(key, (buffer, {getTargetSize}) {
    if (buffer.length > 16 * 1024 * 1024) {
      buffer.dispose();
      throw const FormatException('Avatar image exceeds its size limit');
    }
    return decode(
      buffer,
      getTargetSize: (width, height) {
        if (width <= 0 ||
            height <= 0 ||
            width > 8192 ||
            height > 8192 ||
            width * height > 16777216) {
          throw const FormatException('Avatar dimensions exceed their limit');
        }
        return getTargetSize!(width, height);
      },
    );
  });
}
