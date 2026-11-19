import 'dart:async';

import 'conversation_tools_backend.dart';

/// Both composers share one room-scoped Matrix typing lease for this account.
class TypingActivity {
  ConversationToolsBackend? _backend;
  Object? _owner;
  String? _wanted, _sent;
  Timer? _idle;
  bool _running = false, _refresh = false, _closed = false;
  DateTime? _lastNotice;

  void edited(Object owner, ConversationToolsBackend backend, String room) {
    if (_closed) return;
    _owner = owner;
    _backend = backend;
    _wanted = room;
    _idle?.cancel();
    _idle = Timer(const Duration(seconds: 4), () => stop(owner));
    if (_lastNotice == null ||
        DateTime.now().difference(_lastNotice!) >= const Duration(seconds: 4)) {
      _refresh = true;
    }
    unawaited(_update());
  }

  void stop(Object owner) {
    if (identical(owner, _owner)) clear();
  }

  void clear() {
    _owner = null;
    _wanted = null;
    _refresh = false;
    _idle?.cancel();
    unawaited(_update());
  }

  Future<void> _update() async {
    if (_running || _backend == null) return;
    _running = true;
    try {
      while (!_closed || _sent != null) {
        if (_sent != null && _wanted != _sent) {
          final old = _sent!;
          _sent = null;
          _lastNotice = null;
          try {
            await _backend!.typingNotice(old, false);
          } catch (_) {}
        } else if (_wanted != null && (_wanted != _sent || _refresh)) {
          _sent = _wanted;
          _refresh = false;
          _lastNotice = DateTime.now();
          try {
            await _backend!.typingNotice(_sent!, true);
          } catch (_) {}
        } else {
          break;
        }
      }
    } finally {
      _running = false;
    }
  }

  void dispose() {
    clear();
    _closed = true;
  }
}
