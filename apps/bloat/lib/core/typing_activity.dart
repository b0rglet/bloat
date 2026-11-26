import 'dart:async';

import 'conversation_tools_backend.dart';

/// Both composers share one room-scoped Matrix typing lease for this account.
class TypingActivity {
  ConversationToolsBackend? _backend;
  Object? _owner;
  String? _wanted, _sent;
  Timer? _idle, _renew;
  bool _running = false, _refresh = false, _closed = false;
  bool _editedSinceNotice = false;

  void edited(Object owner, ConversationToolsBackend backend, String room) {
    if (_closed) return;
    _owner = owner;
    _backend = backend;
    _wanted = room;
    _idle?.cancel();
    _idle = Timer(const Duration(seconds: 4), () => stop(owner));
    _editedSinceNotice = true;
    if (_renew == null) _refresh = true;
    unawaited(_update());
  }

  void stop(Object owner) {
    if (identical(owner, _owner)) clear();
  }

  void clear() {
    _owner = null;
    _wanted = null;
    _refresh = false;
    _editedSinceNotice = false;
    _idle?.cancel();
    _renew?.cancel();
    _renew = null;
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
          _renew?.cancel();
          _renew = null;
          try {
            await _backend!.typingNotice(old, false);
          } catch (_) {}
        } else if (_wanted != null && (_wanted != _sent || _refresh)) {
          _sent = _wanted;
          _refresh = false;
          _editedSinceNotice = false;
          // The SDK accepts renewals after three seconds and advertises a
          // four-second lease. Renew within that window while editing continues.
          _renew = Timer(const Duration(milliseconds: 3350), () {
            _renew = null;
            if (!_editedSinceNotice || _wanted == null || _closed) return;
            _refresh = true;
            unawaited(_update());
          });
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
