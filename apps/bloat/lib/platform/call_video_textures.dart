import 'package:desktop_services/desktop_services.dart';

import '../core/call_backend.dart';

/// Call video textures from desktop_services, where it has them (macOS).
class DesktopCallVideoTextures implements CallVideoTextures {
  const DesktopCallVideoTextures();

  @override
  bool get supported => DesktopVideoTexture.supported;

  @override
  Future<CallVideoTexture> create() async =>
      _DesktopCallVideoTexture(await DesktopVideoTexture.create());
}

class _DesktopCallVideoTexture implements CallVideoTexture {
  _DesktopCallVideoTexture(this._texture);
  final DesktopVideoTexture _texture;

  @override
  int get textureId => _texture.textureId;

  @override
  int get sinkAddress => _texture.sinkAddress;

  @override
  Future<bool> waitForFirstRead() => _texture.waitForFirstRead();

  @override
  Future<void> dispose() => _texture.dispose();
}
