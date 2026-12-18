import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'models.dart';

/// A Flutter texture that native code fills with video frames, so frames
/// never pass through Dart. Show it with `Texture(textureId: textureId)`.
///
/// Hand [sinkAddress] to the producer: the address of a sink block (40 bytes,
/// 8-byte aligned: `UInt64` version 1, context, `retain(context)`,
/// `release(context)`, `push(context, CVPixelBufferRef)`), where `push`
/// borrows the buffer for the call. The block stays valid until [dispose];
/// a producer that retained it keeps it alive after that, and frames it
/// pushes then are ignored. macOS and iOS.
class DesktopVideoTexture {
  DesktopVideoTexture._(this.textureId, this.sinkAddress);

  static const channel = MethodChannel('dev.slopbot.desktop_services/video');

  static bool get supported =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.macOS ||
          defaultTargetPlatform == TargetPlatform.iOS);

  final int textureId;
  final int sinkAddress;
  bool _disposed = false;
  Future<bool>? _firstRead;

  /// On macOS, waits for the renderer to read a pixel buffer. Closing the
  /// texture before that happens completes the pending request with false.
  Future<bool> waitForFirstRead() {
    if (_disposed) return Future.value(false);
    if (defaultTargetPlatform != TargetPlatform.macOS) {
      throw const DesktopException(
        DesktopErrorCode.unsupported,
        'Video frame confirmation requires macOS.',
      );
    }
    return _firstRead ??= _invoke<bool>('waitForFirstRead', {
      'id': textureId,
    }).then((read) => !_disposed && read == true);
  }

  static Future<DesktopVideoTexture> create() async {
    if (!supported) {
      throw const DesktopException(
        DesktopErrorCode.unsupported,
        'Video textures are not supported on this platform.',
      );
    }
    final reply = await _invoke<Map<Object?, Object?>>('create');
    final id = reply?['id'], sink = reply?['sink'];
    if (id is! int || sink is! int || sink == 0) {
      throw const DesktopException(
        DesktopErrorCode.failed,
        'Could not create a video texture.',
      );
    }
    return DesktopVideoTexture._(id, sink);
  }

  /// Removes the texture. Its sink block stays valid while a producer holds
  /// it.
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    await _invoke<void>('dispose', {'id': textureId});
  }

  static Future<T?> _invoke<T>(String method, [Object? arguments]) async {
    try {
      return await channel.invokeMethod<T>(method, arguments);
    } on MissingPluginException {
      throw const DesktopException(
        DesktopErrorCode.unsupported,
        'Desktop implementation is not registered.',
      );
    } on PlatformException catch (error) {
      throw DesktopException(
        DesktopErrorCode.values
                .where((code) => code.name == error.code)
                .firstOrNull ??
            DesktopErrorCode.failed,
        error.message ?? 'The video texture operation failed.',
      );
    }
  }
}
