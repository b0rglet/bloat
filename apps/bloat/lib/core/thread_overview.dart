import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import 'chat_controller.dart';
import 'models.dart';
import 'thread_backend.dart';

/// Presentation-only directory. Every server page is SDK-decrypted in Rust.
/// Loading an overview never reports message exposure or advances receipts.
class ThreadOverviewController extends ChangeNotifier {
  ThreadOverviewController(this.chat) {
    chat.selection.addListener(_roomChanged);
    chat.rooms.addListener(_roomsChanged);
    chat.timeline.addListener(_roomTimelineChanged);
    chat.connection.addListener(_connectionChanged);
    chat.threadPanel.addListener(_paneChanged);
    chat.threadReads.addListener(_readChanged);
    _roomChanged();
    _paneChanged();
  }
  final ChatController chat;
  String? _room;
  ChatRoom? _lastOverviewRoom;
  Map<String, (int, String?, String, MessageKind)> _roomThreads = {};
  Map<String, String> _roomReads = {};

  void _roomTimelineChanged() {
    final timeline = chat.timeline.value;
    final next = <String, (int, String?, String, MessageKind)>{
      if (timeline.room?.id == _room)
        for (final message in timeline.messages)
          if (message.eventId != null &&
              (message.threadReplyCount > 0 || message.threadRootId != null))
            message.eventId!: (
              message.threadReplyCount,
              message.threadRootId,
              message.previewBody,
              message.kind,
            ),
    };
    if (!mapEquals(next, _roomThreads)) {
      _roomThreads = next;
      _activity();
    }
  }

  ChatRoom? get _roomSummary =>
      chat.rooms.value.where((room) => room.id == _room).firstOrNull;
  final _server = <String, ThreadOverviewEntry>{};
  String? nextBatch, error;
  bool loading = false, _visible = false, _disposed = false, _dirty = true;
  bool _hasServerPage = false;
  bool _refreshAfterLoad = false;
  int _generation = 0, _pages = 1;
  Timer? _refreshTimer;
  ChatController? _pane;
  bool get hasMore => nextBatch != null;
  bool get hasServerPage => _hasServerPage;
  bool get online => chat.connection.value == ConnectionStatus.online;
  List<ThreadOverviewEntry> get items {
    final all = Map.of(_server);
    final room = _roomSummary;
    final unread = {
      for (final thread in room?.unreadThreads ?? const <UnreadThread>[])
        thread.root: thread,
    };
    final state = chat.timeline.value;
    if (state.room?.id == _room) {
      for (final message in state.messages) {
        if (message.eventId != null &&
            message.threadReplyCount > 0 &&
            (message.threadRootId == null ||
                message.threadRootId == message.eventId) &&
            _canAddFallback(message.eventId!)) {
          all.putIfAbsent(
            message.eventId!,
            () => ThreadOverviewEntry(
              root: ThreadMessagePreview.fromMessage(message),
              replyCount: message.threadReplyCount,
              unreadCount: unread[message.eventId]?.unread,
              mentionCount: unread[message.eventId]?.mentions,
            ),
          );
        }
      }
    }
    final thread = _pane?.timeline.value;
    if (thread?.room?.id == _room && thread?.threadRootId != null) {
      final root = thread!.messages
          .where((m) => m.eventId == thread.threadRootId)
          .firstOrNull;
      final replies = thread.messages
          .where(
            (m) =>
                m.eventId != null &&
                m.eventId != thread.threadRootId &&
                m.kind != MessageKind.redacted,
          )
          .toList();
      if (root != null &&
          replies.isNotEmpty &&
          _canAddFallback(root.eventId!)) {
        final old = all[root.eventId];
        all[root.eventId!] = ThreadOverviewEntry(
          root: ThreadMessagePreview.fromMessage(root),
          latest: ThreadMessagePreview.fromMessage(replies.last),
          unreadCount: unread[root.eventId]?.unread ?? old?.unreadCount,
          mentionCount: unread[root.eventId]?.mentions ?? old?.mentionCount,
          replyCount: math.max(
            math.max(root.threadReplyCount, replies.length),
            old?.replyCount ?? 0,
          ),
        );
      }
    }
    return all.values.where((item) => item.replyCount > 0).toList()
      ..sort(sort.compare);
  }

  ThreadSort get sort => chat.workspace.threadSort;

  Future<void> setSort(ThreadSort value) async {
    if (sort == value) return;
    chat.setThreadSort(value);
    _notify();
    if (loading) {
      _refreshAfterLoad = true;
    } else if (value == ThreadSort.creationDate && hasMore) {
      await loadMore();
    }
  }

  // Loaded timeline summaries can outlive redacted/deleted replies. Once the
  // directory covers a root, keep the SDK server result authoritative instead
  // of promoting stale summaries back into phantom thread entries. Before a
  // fetch (or for unloaded older pages), local summaries remain useful offline.
  bool _canAddFallback(String root) =>
      !_hasServerPage || (hasMore && !_server.containsKey(root));

  void setVisible(bool value) {
    if (_disposed || value == _visible) return;
    _visible = value;
    if (!value) {
      _refreshTimer?.cancel();
      _refreshTimer = null;
    } else if (_dirty) {
      unawaited(_fetch(more: false, background: true));
    }
  }

  void _roomChanged() {
    final room = chat.selection.value?.id;
    if (room == _room) return;
    _room = room;
    _lastOverviewRoom = _roomSummary;
    _roomThreads = {};
    _roomReads = _currentRoomReads();
    _generation++;
    _refreshTimer?.cancel();
    _refreshTimer = null;
    _server.clear();
    _refreshAfterLoad = false;
    _hasServerPage = false;
    nextBatch = null;
    error = null;
    loading = false;
    _pages = room == null ? 1 : chat.threadOverviewPages(room);
    _dirty = true;
    _notify();
    if (_visible) unawaited(_fetch(more: false, background: true));
  }

  void _paneChanged() {
    _pane?.timeline.removeListener(_activity);
    _pane = chat.threadPanel.value;
    _pane?.timeline.addListener(_activity);
    _activity();
  }

  void _connectionChanged() {
    if (_visible && online) unawaited(_fetch(more: false, background: true));
  }

  Map<String, String> _currentRoomReads() => {
    for (final p in chat.threadReads.value.values)
      if (p.roomId == _room) p.rootEventId: p.eventId,
  };

  void _readChanged() {
    if (_disposed) return;
    final next = _currentRoomReads();
    if (mapEquals(next, _roomReads)) return;
    _roomReads = next;
    if (loading && _visible && online) {
      _dirty = true;
      _refreshAfterLoad = true;
      _notify();
    } else {
      _activity();
    }
  }

  void _roomsChanged() {
    final selected = _roomSummary;
    if (listEquals(selected?.unreadThreads, _lastOverviewRoom?.unreadThreads)) {
      return;
    }
    _lastOverviewRoom = selected;
    _activity();
  }

  void _activity() {
    if (_disposed) return;
    _dirty = true;
    _notify();
    // Throttle SDK snapshots; continuous traffic cannot postpone a refresh.
    if (_visible && online && _refreshTimer == null) {
      _refreshTimer = Timer(const Duration(seconds: 1), () {
        _refreshTimer = null;
        if (loading) {
          _refreshAfterLoad = true;
        } else {
          unawaited(_fetch(more: false, background: true));
        }
      });
    }
  }

  Future<void> refresh() => _fetch(more: false);
  Future<void> loadMore() => _fetch(more: true);
  Future<void> _fetch({required bool more, bool background = false}) async {
    if (_disposed ||
        loading ||
        _room == null ||
        !online ||
        chat.backend is! ThreadOverviewBackend ||
        more && nextBatch == null) {
      return;
    }
    final generation = _generation, room = _room!;
    loading = true;
    error = null;
    _dirty = false;
    _notify();
    try {
      final order = sort;
      final byCreation = order == ThreadSort.creationDate;
      // Matrix returns active threads first. Walk the remaining pages for a
      // complete creation-date sort. On ordinary sync updates, stop when the
      // new activity overlaps the directory we have already loaded.
      final updateHead = background && byCreation && _hasServerPage && !hasMore;
      final found = more ? Map.of(_server) : <String, ThreadOverviewEntry>{};
      final seen = <String?>{};
      String? token = more ? nextBatch : null;
      var pages = 0;
      final startedVisible = _visible;
      while (true) {
        seen.add(token);
        final result = await (chat.backend as ThreadOverviewBackend)
            .listThreads(room, from: token);
        if (_disposed || generation != _generation) return;
        final overlaps =
            updateHead &&
            result.items.any((item) => _server.containsKey(item.root.eventId));
        for (final item in result.items) {
          found[item.root.eventId] = item;
        }
        pages++;
        token = result.nextBatch;
        if (token == null) break;
        if (seen.contains(token)) {
          throw const ChatFailure(
            'The server repeated a thread page. Refresh to try again.',
          );
        }
        if (overlaps) {
          _server.addAll(found);
          return;
        }
        if (startedVisible && !_visible || !online || sort != order) {
          _dirty = true;
          break;
        }
        if (!byCreation && pages >= (more ? 1 : _pages)) break;
        if (byCreation && !_hasServerPage) {
          _server.addAll(found);
          _hasServerPage = true;
          nextBatch = token;
          _notify();
        }
      }
      _server
        ..clear()
        ..addAll(found);
      nextBatch = token;
      _hasServerPage = true;
      if (!byCreation) {
        _pages = more ? _pages + pages : math.max(1, pages);
        chat.rememberThreadOverviewPages(room, _pages);
      }
    } catch (failure) {
      if (!_disposed && generation == _generation) {
        error = failure is ChatFailure
            ? failure.message
            : 'Could not load threads. Try again.';
        _dirty = true;
      }
    } finally {
      if (!_disposed && generation == _generation) {
        loading = false;
        _notify();
        if (_refreshAfterLoad) {
          _refreshAfterLoad = false;
          if (_visible && online) {
            // This fetch also covers activity whose timer has not fired yet.
            _refreshTimer?.cancel();
            _refreshTimer = null;
            unawaited(_fetch(more: false, background: true));
          }
        }
      }
    }
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _generation++;
    _refreshTimer?.cancel();
    chat.selection.removeListener(_roomChanged);
    chat.rooms.removeListener(_roomsChanged);
    chat.timeline.removeListener(_roomTimelineChanged);
    chat.connection.removeListener(_connectionChanged);
    chat.threadPanel.removeListener(_paneChanged);
    chat.threadReads.removeListener(_readChanged);
    _pane?.timeline.removeListener(_activity);
    super.dispose();
  }
}
