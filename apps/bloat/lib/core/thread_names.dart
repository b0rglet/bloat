import 'dart:async';

import 'package:flutter/foundation.dart';

import 'models.dart';

class ThreadName {
  const ThreadName({
    this.name,
    this.canRename = false,
    this.pendingName,
    this.sendFailed = false,
    this.error,
  });
  final String? name, pendingName, error;
  final bool canRename, sendFailed;
}

abstract interface class ThreadNamesBackend {
  Stream<ThreadName> watchThreadName(String roomId, String rootEventId);
  Future<void> setThreadName(String roomId, String rootEventId, String name);
  Future<void> updateThreadNameSend(
    String roomId,
    String rootEventId, {
    required bool retry,
  });
}

/// Account-scoped, reference-counted presentation subscriptions. Visible labels
/// share one native stream per root; disabling cancels every subscription.
class ThreadNamesController extends ChangeNotifier {
  ThreadNamesController(Object backend)
    : _backend = backend is ThreadNamesBackend ? backend : null;
  final ThreadNamesBackend? _backend;
  final _entries = <(String, String), _Entry>{};
  bool _enabled = false, _disposed = false;
  bool get enabled => _enabled && _backend != null && !_disposed;

  void setEnabled(bool value) {
    if (_disposed || _enabled == value) return;
    _enabled = value;
    for (final entry in _entries.entries) {
      _stop(entry.value);
      if (enabled) _start(entry.key, entry.value);
    }
    notifyListeners();
  }

  ThreadName state(String room, String root) => enabled
      ? _entries[(room, root)]?.value ?? const ThreadName()
      : const ThreadName();

  VoidCallback retain(String room, String root) {
    final key = (room, root);
    final entry = _entries.putIfAbsent(key, _Entry.new);
    if (++entry.references == 1 && enabled) _start(key, entry);
    var released = false;
    return () {
      if (released) return;
      released = true;
      if (--entry.references == 0) {
        _entries.remove(key);
        _stop(entry);
      }
    };
  }

  void _start((String, String) key, _Entry entry) {
    final generation = ++entry.generation;
    entry.subscription = _backend!
        .watchThreadName(key.$1, key.$2)
        .listen(
          (value) {
            if (_disposed || !enabled || entry.generation != generation) return;
            entry.value = value;
            notifyListeners();
          },
          onError: (Object error) {
            if (_disposed || !enabled || entry.generation != generation) return;
            entry.value = ThreadName(
              error: error is ChatFailure
                  ? error.message
                  : 'Could not load the thread name. Retry.',
            );
            notifyListeners();
          },
        );
  }

  void _stop(_Entry entry) {
    entry.generation++;
    unawaited(entry.subscription?.cancel());
    entry.subscription = null;
    entry.value = const ThreadName();
  }

  void refresh(String room, String root) {
    final entry = _entries[(room, root)];
    if (entry == null || !enabled) return;
    _stop(entry);
    _start((room, root), entry);
    notifyListeners();
  }

  Future<void> rename(String room, String root, String name) async {
    if (!enabled) {
      throw const ChatFailure(
        'Enable thread names in Experimental settings first.',
      );
    }
    if (name.trim().runes.length > 100) {
      throw const ChatFailure('Thread names must be 100 characters or fewer.');
    }
    await _backend!.setThreadName(room, root, name.trim());
  }

  Future<void> updateSend(
    String room,
    String root, {
    required bool retry,
  }) async {
    if (!enabled) {
      throw const ChatFailure(
        'Enable thread names in Experimental settings first.',
      );
    }
    await _backend!.updateThreadNameSend(room, root, retry: retry);
  }

  @override
  void dispose() {
    _disposed = true;
    for (final entry in _entries.values) {
      _stop(entry);
    }
    _entries.clear();
    super.dispose();
  }
}

class _Entry {
  int references = 0, generation = 0;
  ThreadName value = const ThreadName();
  StreamSubscription<ThreadName>? subscription;
}
