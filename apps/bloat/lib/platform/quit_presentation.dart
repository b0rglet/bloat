import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// macOS presentation and experimental Windows activation coordination.
/// Persistence remains with the current account owner.
class QuitPresentation {
  const QuitPresentation();
  static const _channel = MethodChannel('dev.slopbot.bloat/quit');
  static const _windows = MethodChannel('dev.slopbot.bloat/windowsStartup');

  void attach(void Function() onReopen) {
    _channel.setMethodCallHandler((call) async {
      if (call.method != 'reopen') throw MissingPluginException();
      onReopen();
    });
  }

  void dispose() => _channel.setMethodCallHandler(null);
  Future<void> begin() => _invoke('begin');
  Future<void> restore() => _invoke('restore');
  Future<void> finish() => _invoke('finish');

  Future<bool> isUserInitiated() async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.macOS) return false;
    try {
      return await _channel.invokeMethod<bool>('userInitiated') ?? false;
    } on MissingPluginException {
      return false;
    }
  }

  Future<void> _invoke(String method) async {
    if (kIsWeb) return;
    final channel = switch (defaultTargetPlatform) {
      TargetPlatform.macOS => _channel,
      TargetPlatform.windows => _windows,
      _ => null,
    };
    if (channel == null) return;
    try {
      await channel.invokeMethod<void>(method);
    } on MissingPluginException {
      // The Windows WIP channel is absent by default. Checked shutdown remains
      // in Dart; this never enables fast quit or unsupported OS capabilities.
    }
  }
}
