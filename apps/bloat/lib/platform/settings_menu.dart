import 'package:flutter/services.dart';

/// Routes the native application menu to the app's single Settings surface.
class SettingsMenu {
  static const _channel = MethodChannel('dev.slopbot.bloat/settings');
  static Object? _owner;
  Object? _attachment;

  void attach(bool Function() onOpen) {
    _owner = _attachment = Object();
    _channel.setMethodCallHandler((call) async {
      if (call.method != 'show') throw MissingPluginException();
      return onOpen();
    });
  }

  void dispose() {
    if (_attachment != null && identical(_owner, _attachment)) {
      _owner = null;
      _channel.setMethodCallHandler(null);
    }
    _attachment = null;
  }
}
