import 'package:flutter/services.dart';

/// The app menu opens the same information pane as the in-window controls.
class AboutMenu {
  AboutMenu();
  static const _channel = MethodChannel('dev.slopbot.bloat/about');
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
