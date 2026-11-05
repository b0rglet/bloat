import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// macOS presentation only. Persistence remains with the current account owner.
class QuitPresentation {
  const QuitPresentation();
  static const _channel = MethodChannel('dev.slopbot.bloat/quit');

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
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.macOS) return;
    try {
      await _channel.invokeMethod<void>(method);
    } on MissingPluginException {
      // Non-macOS/headless widget hosts retain checked shutdown without chrome.
    }
  }
}
