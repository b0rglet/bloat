import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Native quit presentation and activation coordination.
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
    if (kIsWeb ||
        (defaultTargetPlatform != TargetPlatform.macOS &&
            defaultTargetPlatform != TargetPlatform.linux)) {
      return false;
    }
    try {
      return await _channel.invokeMethod<bool>('userInitiated') ?? false;
    } on MissingPluginException {
      return false;
    }
  }

  Future<void> _invoke(String method) async {
    if (kIsWeb) return;
    final channel = switch (defaultTargetPlatform) {
      TargetPlatform.macOS || TargetPlatform.linux => _channel,
      TargetPlatform.windows => _windows,
      _ => null,
    };
    if (channel == null) return;
    try {
      await channel.invokeMethod<void>(method);
    } on MissingPluginException {
      // Headless tests have no native presentation channel. Persistence still
      // completes through the account's checked shutdown path.
    }
  }
}
