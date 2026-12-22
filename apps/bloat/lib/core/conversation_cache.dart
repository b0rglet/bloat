import 'package:flutter/foundation.dart';

import 'models.dart';

/// Memory for keeping recently viewed conversations ready.
enum ConversationCacheLimit {
  off(0, 'Off'),
  mib64(64, '64 MiB'),
  mib256(256, '256 MiB'),
  mib512(512, '512 MiB'),
  gib1(1024, '1 GiB'),
  gib2(2048, '2 GiB'),
  gib3(3072, '3 GiB'),
  gib5(5120, '5 GiB');

  const ConversationCacheLimit(this.mebibytes, this.label);
  final int mebibytes;
  final String label;

  /// The limit on message snapshots.
  int get bytes => mebibytes * 1024 * 1024;

  /// Rooms whose live history stays loaded, shared by signed-in accounts: one
  /// for every 100 MiB, and never fewer than [minimumWarmRooms] per account.
  /// A live room with 500 encrypted messages measured a few MiB.
  int get warmRooms => (mebibytes ~/ 100).clamp(minimumWarmRooms, 50);

  /// Live rooms each account keeps however small the limit.
  static const minimumWarmRooms = 3;

  /// Live rooms for each of [accounts] signed-in accounts.
  int warmRoomsPerAccount(int accounts) => accounts <= 0
      ? warmRooms
      : (warmRooms ~/ accounts).clamp(minimumWarmRooms, warmRooms);
}

typedef _Key = ({Object account, String room, String? thread});
typedef _Window = ({
  List<ChatMessage> messages,
  List<ChatMessage>? messagesWithMembership,
  String? focus,
  int bytes,
});

/// Display snapshots only. Entries never own SDK timelines or decoded media.
class ConversationCache extends ChangeNotifier {
  final _windows = <_Key, _Window>{};
  int _maxBytes = ConversationCacheLimit.gib1.bytes;
  int _bytes = 0;
  int get estimatedBytes => _bytes;

  set maxBytes(int value) {
    RangeError.checkNotNegative(value, 'maxBytes');
    if (value == _maxBytes) return;
    _maxBytes = value;
    _trim();
    notifyListeners();
  }

  void store(Object account, TimelineState state) {
    final room = state.room;
    if (room == null ||
        state.loading ||
        state.error != null ||
        state.awaitingHistory) {
      return;
    }
    final key = (account: account, room: room.id, thread: state.threadRootId);
    final hadEntry = _windows.containsKey(key);
    _remove(key);
    final rows = state.messagesWithMembership ?? state.messages;
    if (_maxBytes == 0 || rows.isEmpty) {
      if (hadEntry) notifyListeners();
      return;
    }
    var bytes =
        256 +
        _string(room.id) +
        _string(state.threadRootId) +
        _string(state.focusEventId);
    // The two lists share message objects. Charge the extra references once.
    if (state.messagesWithMembership != null) {
      bytes += 32 + 8 * state.messages.length;
    }
    for (final message in rows) {
      bytes += _messageBytes(message);
      if (bytes > _maxBytes) {
        if (hadEntry) notifyListeners();
        return;
      }
    }
    _windows[key] = (
      messages: state.messages,
      messagesWithMembership: state.messagesWithMembership,
      focus: state.focusEventId,
      bytes: bytes,
    );
    _bytes += bytes;
    final evicted = _bytes > _maxBytes;
    _trim();
    if (hadEntry || evicted) notifyListeners();
  }

  List<ChatMessage>? lookup(
    Object account,
    String room,
    String? thread, {
    String? focus,
    bool showJoinsAndLeaves = false,
  }) {
    final key = (account: account, room: room, thread: thread);
    final window = _windows[key];
    if (window == null ||
        (focus == null
            ? window.focus != null
            : !window.messages.any(
                (m) => m.eventId == focus || m.id == focus,
              ))) {
      return null;
    }
    _windows.remove(key);
    _windows[key] = window;
    return showJoinsAndLeaves
        ? window.messagesWithMembership ?? window.messages
        : window.messages;
  }

  void forgetWindow(Object account, String room, String? thread) {
    final key = (account: account, room: room, thread: thread);
    if (!_windows.containsKey(key)) return;
    _remove(key);
    notifyListeners();
  }

  void retainRooms(Object account, Set<String> joined) => _discardWhere(
    (key) => identical(key.account, account) && !joined.contains(key.room),
  );

  void forgetAccount(Object account) =>
      _discardWhere((key) => identical(key.account, account));

  void clear() {
    if (_windows.isEmpty) return;
    _windows.clear();
    _bytes = 0;
    notifyListeners();
  }

  void _discardWhere(bool Function(_Key) discard) {
    final removed = _windows.keys.where(discard).toList();
    for (final key in removed) {
      _remove(key);
    }
    if (removed.isNotEmpty) notifyListeners();
  }

  void _trim() {
    while (_bytes > _maxBytes && _windows.isNotEmpty) {
      _remove(_windows.keys.first);
    }
  }

  void _remove(_Key key) => _bytes -= _windows.remove(key)?.bytes ?? 0;

  // Charge two bytes per UTF-16 code unit, plus object, reference and list
  // overhead. Shared strings are deliberately charged on each use. This is a
  // bound on estimated retained snapshots, independent of the Dart heap size.
  static int _string(String? s) => s == null ? 0 : 32 + 2 * s.length;
  static int _attachment(Attachment? a) => a == null
      ? 0
      : 128 + _string(a.name) + _string(a.mime) + _string(a.contentRevision);
  static int _messageBytes(ChatMessage m) {
    var size =
        512 +
        _string(m.id) +
        _string(m.eventId) +
        _string(m.threadRootId) +
        _string(m.senderId) +
        _string(m.senderName) +
        _string(m.senderAvatar) +
        _string(m.body) +
        _string(m.formattedBody) +
        _string(m.deletedBody) +
        _string(m.deletedFormattedBody) +
        _string(m.transactionId) +
        _attachment(m.attachment);
    if (m.reply case final r?) {
      size +=
          96 +
          _string(r.eventId) +
          _string(r.senderId) +
          _string(r.senderName) +
          _string(r.body) +
          _attachment(r.image);
    }
    for (final r in m.readers) {
      size += 80 + _string(r.userId);
    }
    for (final r in m.reactions) {
      size += 112 + _string(r.key);
      for (final sender in r.senders) {
        size += 8 + _string(sender);
      }
    }
    for (final p in m.pendingChanges) {
      size += 64 + _string(p.transactionId) + _string(p.kind);
    }
    if (m.poll case final p?) {
      size += 128 + _string(p.question);
      for (final a in p.answers) {
        size += 80 + _string(a.id) + _string(a.text);
      }
    }
    return size;
  }
}
