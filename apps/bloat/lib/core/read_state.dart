import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import 'models.dart';
import 'room_management_backend.dart';
import 'persistence_bounds.dart';

const maxReadProgressRooms = 2000;
const maxReadProgressBytes = 8 * 1024 * 1024;

abstract interface class ReadStateBackend {
  Future<RoomChange> advanceReadState(
    String roomId,
    String seenEventId,
    String? fullyReadEventId,
    bool sharePublic,
  );
  Future<RoomChange> setRoomUnread(String roomId, bool unread);
}

/// Contains event IDs only. Stored inside the account's encrypted workspace.
@immutable
class RoomReadProgress {
  const RoomReadProgress({
    this.seen,
    this.fullyRead,
    this.viewed = const [],
    this.olderUnread = 0,
    this.unreadFrom,
    this.clearedLatest,
    this.pending = false,
    this.reminder,
    this.reminderPending = false,
  });
  final String? seen, fullyRead, clearedLatest, unreadFrom;
  final List<String> viewed;
  // Number of unviewed messages preceding unreadFrom in the live timeline.
  // Older workspaces saved a count without its position. Rebase that count
  // against the SDK when the live timeline first becomes available.
  final int olderUnread;
  final bool pending, reminderPending;
  final bool? reminder;

  bool get isPersistable =>
      viewed.length <= 1000 &&
      olderUnread >= 0 &&
      olderUnread <= 0xffffffff &&
      [
        seen,
        fullyRead,
        clearedLatest,
        unreadFrom,
        ...viewed,
      ].whereType<String>().every(timelineIdentityBounds.accepts);

  Map<String, Object?> toJson() => {
    'seen': seen,
    'fullyRead': fullyRead,
    'viewed': viewed,
    'olderUnread': olderUnread,
    if (unreadFrom != null) 'unreadFrom': unreadFrom,
    'clearedLatest': clearedLatest,
    'pending': pending,
    'reminder': reminder,
    'reminderPending': reminderPending,
  };
  factory RoomReadProgress.fromJson(Map<String, dynamic> json) {
    final seen = json['seen'] as String?;
    final value = RoomReadProgress(
      seen: seen,
      fullyRead: json['fullyRead'] as String?,
      viewed: List<String>.from(json['viewed'] as List),
      olderUnread: json['olderUnread'] as int,
      unreadFrom: json['unreadFrom'] as String?,
      clearedLatest: json['clearedLatest'] as String?,
      // A receipt without a target cannot be sent; retain all other progress.
      pending: (json['pending'] as bool) && seen != null,
      reminder: json['reminder'] as bool?,
      reminderPending: json['reminderPending'] as bool,
    );
    if (!value.isPersistable) {
      throw const FormatException('Invalid saved read progress.');
    }
    return value;
  }
}

/// Rendered portions of a message; layout identifies body/reflow changes.
@immutable
class MessageVisibility {
  const MessageVisibility(
    this.eventId,
    this.from,
    this.to,
    this.layout, {
    this.content,
  });
  final String eventId;
  final double from, to;
  final int layout;
  final int? content;
  @override
  bool operator ==(Object other) =>
      other is MessageVisibility &&
      eventId == other.eventId &&
      from == other.from &&
      to == other.to &&
      layout == other.layout &&
      content == other.content;
  @override
  int get hashCode => Object.hash(eventId, from, to, layout, content);
}

@immutable
class ConversationVisibility {
  const ConversationVisibility({
    this.roomId,
    this.generation = 0,
    this.messages = const [],
  });
  final String? roomId;
  final int generation;
  final List<MessageVisibility> messages;
  @override
  bool operator ==(Object other) =>
      other is ConversationVisibility &&
      roomId == other.roomId &&
      generation == other.generation &&
      listEquals(messages, other.messages);
  @override
  int get hashCode => Object.hash(roomId, generation, Object.hashAll(messages));
}

class _ReadItem {
  _ReadItem(ChatMessage message)
    : id = message.eventId!,
      content = Object.hash(message.body, message.kind),
      own = message.isOwn,
      readable = message.kind != MessageKind.missingKeys,
      counted = !message.isOwn && message.kind != MessageKind.redacted,
      highlighted = message.highlighted,
      notifiable = message.notifiable;
  final String id;
  final int content;
  final bool own, readable, counted, highlighted, notifiable;
}

typedef _ReadCounts = ({int unread, int notifications, int mentions});

_ReadCounts _sdkCounts(ChatRoom room) => (
  unread: room.unreadCount,
  notifications: room.notificationCount,
  mentions: room.mentionCount,
);

class _Window {
  _Window(TimelineState state, this.unreadAtSnapshot)
    : room = state.room!,
      items = state.messages
          .where((m) => m.eventId != null)
          .map(_ReadItem.new)
          .toList(),
      threaded = state.isThread,
      readStartKnown = state.readStartKnown,
      read = persistableTimelineIdentity(state.readEventId),
      fullyRead = persistableTimelineIdentity(state.fullyReadEventId) {
    positions = {for (var i = 0; i < items.length; i++) items[i].id: i};
  }
  final List<_ReadItem> items;
  final ChatRoom room;
  final bool readStartKnown, threaded;
  final String? read, fullyRead;
  late final Map<String, int> positions;
  int index(String? id) => positions[id] ?? -1;

  // Earliest row that the SDK count or an overlapping live window places in
  // the unread range. This estimate never advances a receipt.
  int unreadStart = 0;
  // With no preview ID, only allocate the count observed with this live
  // snapshot to its rows. A later increase can belong to a closed room.
  int unreadAtSnapshot;

  int sdkStart(ChatRoom raw) {
    final receipt = index(raw.readEventId ?? read);
    if (raw.latestEventId != null && !containsTail(raw)) {
      return receipt >= 0 ? receipt + 1 : items.length;
    }
    var remaining = raw.latestEventId == null
        ? math.min(unreadAtSnapshot, raw.unreadCount)
        : raw.unreadCount;
    var start = items.length;
    while (start > receipt + 1 && remaining > 0) {
      if (items[--start].counted) remaining--;
    }
    return start;
  }

  bool containsTail(ChatRoom raw) =>
      raw.latestEventId != null && raw.latestEventId == items.lastOrNull?.id;

  // The SDK can use room creation as the initial position when the account
  // has no receipt. The beginning of room history alone says nothing about
  // how many of its messages should appear in the sidebar.
  bool hasCountAnchor(ChatRoom raw, RoomReadProgress p) =>
      raw.fullyReadEventId != null ||
      raw.readEventId != null ||
      read != null ||
      p.clearedLatest != null;
}

/// Event ordering comes solely from SDK timeline snapshots. There are no event
/// ID comparisons or timestamp heuristics. Sparse viewed IDs retain unread gaps.
class ReadTracker extends ChangeNotifier {
  ReadTracker(
    Map<String, RoomReadProgress> initial, {
    this.maxRooms = maxReadProgressRooms,
    this.maxBytes = maxReadProgressBytes,
  }) : assert(maxRooms > 0),
       assert(maxBytes >= 2) {
    for (final entry in initial.entries) {
      _put(entry.key, entry.value, notify: false);
    }
  }
  final int maxRooms, maxBytes;
  final _progress = <String, RoomReadProgress>{};
  final _sizes = <String, int>{};
  int _usedBytes = 1;
  bool _capacityLimited = false;
  bool _identityLimited = false;
  String? get capacityWarning => _identityLimited
      ? 'Some messages have unsupported identifiers; their read status has not been saved locally.'
      : _capacityLimited
      ? 'Local read tracking is full. Pending progress has been kept; some messages may remain unread until synchronization catches up.'
      : null;
  final _windows = <String, _Window>{};
  final _historyWindows = <String, _Window>{};
  final _rooms = <String, ChatRoom>{};
  // SDK counts can change before its latest-event preview. Only the counts
  // already outstanding at a local clear can be stale for that event.
  final _countsAtClear = <String, _ReadCounts>{};
  final _viewedSets = Expando<Set<String>>();
  final _coverage = <(String, String), (int, List<(double, double)>)>{};
  Map<String, RoomReadProgress> get progress => Map.unmodifiable(_progress);
  RoomReadProgress? forRoom(String room) => _progress[room];
  bool reminderActive(String room) =>
      _progress[room]?.reminder ?? _rooms[room]?.markedUnread ?? false;

  void roomUpdate(ChatRoom room) {
    final prior = _rooms[room.id];
    _rooms[room.id] = room;
    final p = _progress[room.id];
    if (p != null &&
        !p.reminderPending &&
        p.reminder != null &&
        room.markedUnread == p.reminder) {
      _put(room.id, _copy(p, clearReminder: true));
    }
    if (prior == room) return;
    final previous = _countsAtClear[room.id];
    if (p?.clearedLatest != null &&
        (room.latestEventId == p!.clearedLatest ||
            room.latestEventId == null && previous != null)) {
      _countsAtClear[room.id] = previous == null
          ? _sdkCounts(room)
          : (
              unread: math.min(previous.unread, room.unreadCount),
              notifications: math.min(
                previous.notifications,
                room.notificationCount,
              ),
              mentions: math.min(previous.mentions, room.mentionCount),
            );
    }
    final w = _windows[room.id];
    final progress = _progress[room.id];
    if (w != null && progress != null) {
      w.unreadAtSnapshot = math.min(w.unreadAtSnapshot, room.unreadCount);
      final full = persistableTimelineIdentity(room.fullyReadEventId);
      final fullChanged =
          full != null &&
          prior != null &&
          full != prior.fullyReadEventId &&
          progress.fullyRead == prior.fullyReadEventId;
      final estimated = _estimated(room, progress);
      final estimateChanged =
          prior != null && room.unreadCount != prior.unreadCount && estimated;
      // The SDK raises the count and moves the latest event in separate
      // updates, so a count can arrive while the window still ends at the old
      // latest event. Its new message then looks older than the window; once
      // the latest event reaches the window, the estimate is exact again.
      final tailReached =
          prior != null &&
          room.latestEventId != prior.latestEventId &&
          w.containsTail(room) &&
          estimated;
      if ((fullChanged || estimateChanged || tailReached) &&
          _unplaced(w, room, progress)) {
        // Rebase an unplaced range on new SDK evidence. A seen-only receipt
        // can jump over messages and must preserve the intervening gaps.
        final rebased = _copy(
          progress,
          fullyRead: fullChanged ? full : null,
          range: (older: 0, from: null),
        );
        _put(room.id, _placeUnreadRange(w, null, _tail(w, room), rebased));
      }
      _reconcile(room.id);
    }
  }

  /// The SDK count is this device's estimate of the range: no seen-only
  /// receipt has jumped over messages that the count would then omit.
  bool _estimated(ChatRoom room, RoomReadProgress progress) =>
      room.readEventId == room.fullyReadEventId &&
      (progress.seen == null || progress.seen == progress.fullyRead);

  /// The timeline can be ahead of the room summary, whose latest event the
  /// SDK moves separately. When [w] continues past that event, its own last
  /// message is the room's latest.
  ChatRoom _tail(_Window w, ChatRoom raw) {
    final latest = w.index(raw.latestEventId);
    return latest >= 0 && latest < w.items.length - 1
        ? _withLatest(raw, w.items.last.id)
        : raw;
  }

  ChatRoom _withLatest(ChatRoom room, String latest) => ChatRoom(
    id: room.id,
    name: room.name,
    topic: room.topic,
    encrypted: room.encrypted,
    unreadCount: room.unreadCount,
    notificationCount: room.notificationCount,
    mentionCount: room.mentionCount,
    unreadThreads: room.unreadThreads,
    unreadThreadTotals: room.unreadThreadTotals,
    markedUnread: room.markedUnread,
    latestEventId: latest,
    latestActivityMs: room.latestActivityMs,
    avatar: room.avatar,
    readEventId: room.readEventId,
    fullyReadEventId: room.fullyReadEventId,
    isSpace: room.isSpace,
    spaceChildren: room.spaceChildren,
    notificationMode: room.notificationMode,
    favourite: room.favourite,
  );

  /// No fully-read anchor in this window places the unread range.
  bool _unplaced(_Window w, ChatRoom room, RoomReadProgress progress) =>
      !w.readStartKnown &&
      w.index(progress.fullyRead) < 0 &&
      w.index(persistableTimelineIdentity(room.fullyReadEventId)) < 0 &&
      w.index(w.fullyRead) < 0;

  void timelineUpdate(TimelineState state) {
    final room = state.room;
    if (room == null || state.loading) return;
    final raw = _rooms[room.id] ?? room;
    final window = _Window(state, raw.unreadCount);
    if (state.isReadContext) {
      _historyWindows.remove(room.id);
      _historyWindows[room.id] = window;
      while (_historyWindows.length > 8) {
        _historyWindows.remove(_historyWindows.keys.first);
      }
      if (!_progress.containsKey(room.id)) {
        _put(room.id, _initialProgress(window, raw, historical: true));
      }
      return;
    }
    _historyWindows.remove(room.id);
    final before = _progress[room.id];
    final warningBefore = capacityWarning;
    final previous = _windows[room.id];
    if (previous != null && previous.items.isNotEmpty && window.items.isEmpty) {
      // An empty refresh supplies no ordering evidence.
      return;
    }
    if (before?.clearedLatest != null &&
        before!.clearedLatest == raw.latestEventId &&
        window.index(before.clearedLatest) < 0) {
      return;
    }
    final tail = _tail(window, raw);
    var p = before ?? _initialProgress(window, raw);
    if (before != null &&
        previous != null &&
        !previous.containsTail(tail) &&
        window.containsTail(tail) &&
        _estimated(raw, p) &&
        _unplaced(window, raw, p)) {
      // The window has reached the room's latest event, so the SDK count is
      // an exact estimate again (see roomUpdate).
      p = _copy(p, range: (older: 0, from: null));
    }
    final ranged = _placeUnreadRange(window, previous, tail, p);
    _windows.remove(room.id);
    _windows[room.id] = window;
    while (_windows.length > 8) {
      final removed = _windows.keys.first;
      _windows.remove(removed);
      _coverage.removeWhere((key, _) => key.$1 == removed);
    }
    _put(room.id, ranged, notify: false);
    _reconcile(room.id, notify: false);
    if (!identical(before, _progress[room.id]) ||
        warningBefore != capacityWarning) {
      notifyListeners();
    }
  }

  RoomReadProgress _placeUnreadRange(
    _Window w,
    _Window? previous,
    ChatRoom raw,
    RoomReadProgress p,
  ) {
    final sdkStart = w.sdkStart(raw);
    final sdkOutside = w.containsTail(raw) || raw.latestEventId == null
        ? math.max(
            0,
            (raw.latestEventId == null ? w.unreadAtSnapshot : raw.unreadCount) -
                w.items.skip(sdkStart).where((m) => m.counted).length,
          )
        : 0;
    w.unreadStart = sdkStart;
    if (w.items.isEmpty) return p;
    final first = w.items.first.id;
    final remoteFull = persistableTimelineIdentity(raw.fullyReadEventId);
    if (previous == null &&
        !p.pending &&
        remoteFull != null &&
        remoteFull == raw.readEventId &&
        remoteFull != p.fullyRead &&
        w.index(remoteFull) < 0 &&
        w.index(p.fullyRead) < 0) {
      // The account advanced on another device while this room was closed.
      p = _copy(p, fullyRead: remoteFull, range: (older: 0, from: null));
    }
    var boundary = p.unreadFrom;
    var older = boundary == null ? sdkOutside : p.olderUnread;
    // If the new window starts inside the previous unread range, move only
    // unviewed rows that actually rolled off its front into the older count.
    if (previous != null && boundary != null && w.index(boundary) < 0) {
      final start = previous.index(boundary);
      final end = previous.index(first);
      if (start >= 0 && end > start) {
        older += previous.items
            .getRange(start, end)
            .where((m) => m.counted && !locallyViewed(raw.id, m.id))
            .length;
        boundary = first;
      } else if (start >= 0) {
        // A redaction or filter can remove the boundary while later rows
        // survive. Keep the first surviving row in the same unread range.
        for (final item in previous.items.skip(start + 1)) {
          if (w.index(item.id) >= 0) {
            boundary = item.id;
            break;
          }
        }
      }
    }
    final fence = w.index(boundary);
    if (fence >= 0) {
      var i = fence;
      while (i > 0 && older > 0) {
        final item = w.items[--i];
        if (item.counted && !locallyViewed(raw.id, item.id)) older--;
      }
      w.unreadStart = math.min(w.unreadStart, i);
    }
    final full = w.index(p.fullyRead);
    if ((full >= 0 || w.readStartKnown) && w.hasCountAnchor(raw, p)) {
      w.unreadStart = full + 1;
      older = 0;
    }
    final comparable = boundary == null || fence >= 0 || older == 0;
    final nextBoundary = comparable
        ? (w.unreadStart < w.items.length ? w.items[w.unreadStart].id : null)
        : boundary;
    return _copy(
      p,
      range: (older: older, from: persistableTimelineIdentity(nextBoundary)),
    );
  }

  RoomReadProgress _initialProgress(
    _Window window,
    ChatRoom raw, {
    bool historical = false,
  }) {
    if (historical) {
      return RoomReadProgress(
        fullyRead:
            (window.threaded ? null : window.fullyRead) ??
            persistableTimelineIdentity(raw.fullyReadEventId) ??
            persistableTimelineIdentity(raw.readEventId),
        olderUnread: raw.unreadCount,
      );
    }
    final sdkRead = window.index(
      window.read ?? persistableTimelineIdentity(raw.readEventId),
    );
    return RoomReadProgress(
      // A fresh device may have a seen receipt before it has m.fully_read.
      // The native timeline supplies room creation as a conservative anchor
      // in that case. An already placed SDK read boundary takes precedence over
      // that seed; otherwise opening recovered history makes all old rows unread.
      fullyRead: raw.fullyReadEventId == null && sdkRead >= 0
          ? window.items[sdkRead].id
          : window.fullyRead ??
                persistableTimelineIdentity(raw.fullyReadEventId) ??
                window.read ??
                persistableTimelineIdentity(raw.readEventId),
      viewed: sdkRead < 0 ? const [] : [window.items[sdkRead].id],
    );
  }

  RoomReadProgress _copy(
    RoomReadProgress p, {
    String? seen,
    String? fullyRead,
    List<String>? viewed,
    ({int older, String? from})? range,
    String? clearedLatest,
    bool? pending,
    bool? reminder,
    bool? reminderPending,
    bool clearReminder = false,
  }) => RoomReadProgress(
    seen: seen ?? p.seen,
    fullyRead: fullyRead ?? p.fullyRead,
    viewed: viewed ?? p.viewed,
    olderUnread: range?.older ?? p.olderUnread,
    unreadFrom: range == null ? p.unreadFrom : range.from,
    clearedLatest: clearedLatest ?? p.clearedLatest,
    pending: pending ?? p.pending,
    reminder: clearReminder ? null : reminder ?? p.reminder,
    reminderPending: reminderPending ?? p.reminderPending,
  );

  void _removeProgress(String room) {
    _progress.remove(room);
    _countsAtClear.remove(room);
    _usedBytes -= _sizes.remove(room) ?? 0;
  }

  bool _put(String room, RoomReadProgress next, {bool notify = true}) {
    if (!next.isPersistable) {
      _rejectIdentity(notify: notify);
      return false;
    }
    final old = _progress[room];
    if (old != null &&
        old.seen == next.seen &&
        old.fullyRead == next.fullyRead &&
        old.olderUnread == next.olderUnread &&
        old.unreadFrom == next.unreadFrom &&
        old.clearedLatest == next.clearedLatest &&
        old.pending == next.pending &&
        old.reminder == next.reminder &&
        old.reminderPending == next.reminderPending &&
        listEquals(old.viewed, next.viewed)) {
      // Keep LRU order without serializing an unchanged entry again.
      _progress.remove(room);
      _progress[room] = old;
      return true;
    }
    final warningBefore = capacityWarning;
    // One JSON object's entry contribution includes the comma, rather than
    // braces. For nonempty maps, 1 + sum(costs) is the exact UTF-8 byte count.
    final size = utf8.encode(jsonEncode({room: next.toJson()})).length - 1;
    var count = _progress.length + (old == null ? 1 : 0);
    var bytes = _usedBytes - (_sizes[room] ?? 0) + size;
    final evict = <String>[];
    if (count > maxRooms || bytes > maxBytes) {
      for (final entry in _progress.entries) {
        if (entry.key == room ||
            entry.value.pending ||
            entry.value.reminderPending) {
          continue;
        }
        evict.add(entry.key);
        count--;
        bytes -= _sizes[entry.key]!;
        if (count <= maxRooms && bytes <= maxBytes) break;
      }
    }
    if (count > maxRooms || bytes > maxBytes) {
      // Acknowledged progress can be reconstructed from SDK markers. If even
      // its final flag update cannot fit, release this newly acknowledged slot.
      if (old != null && !next.pending && !next.reminderPending) {
        _removeProgress(room);
        _capacityLimited = false;
        if (notify) notifyListeners();
        return true;
      }
      // Never discard queued offline receipts/reminders to make room. Decline
      // new automatic observations instead, preserving drafts and old work.
      _capacityLimited = true;
      if (notify && warningBefore != capacityWarning) notifyListeners();
      return false;
    }
    for (final key in evict) {
      _removeProgress(key);
    }
    final raw = _rooms[room];
    final baseline = next.clearedLatest == old?.clearedLatest
        ? _countsAtClear[room]
        : null;
    _removeProgress(room);
    if (next.clearedLatest != null &&
        raw != null &&
        (baseline != null ||
            next.clearedLatest != old?.clearedLatest ||
            raw.latestEventId == next.clearedLatest)) {
      _countsAtClear[room] = baseline ?? _sdkCounts(raw);
    }
    _progress[room] = next;
    _sizes[room] = size;
    _usedBytes += size;
    _capacityLimited = false;
    if (notify) notifyListeners();
    return true;
  }

  String? _later(_Window w, String? local, String? remote) {
    local = persistableTimelineIdentity(local);
    remote = persistableTimelineIdentity(remote);
    if (local == null) return remote;
    if (remote == null || local == remote) return local;
    final a = w.index(local), b = w.index(remote);
    return a >= 0 && b > a ? remote : local;
  }

  void _reconcile(String room, {bool notify = true}) {
    final w = _windows[room], p = _progress[room];
    if (w == null || p == null) return;
    final raw = _rooms[room];
    final rawFull = persistableTimelineIdentity(raw?.fullyReadEventId);
    final rawRead = persistableTimelineIdentity(raw?.readEventId);
    final remoteFull = w.index(w.fullyRead) < 0 && w.index(rawFull) >= 0
        ? rawFull
        : _later(w, w.fullyRead, rawFull);
    // A live tail can move past the old local anchor. An authoritative marker
    // inside the new tail covers that older position, including unread gaps.
    var full = w.index(p.fullyRead) < 0 && w.index(remoteFull) >= 0
        ? remoteFull
        : _later(w, p.fullyRead, remoteFull);
    // The first receipt can sync just after the first timeline snapshot during
    // recovery. Apply the same initialization rule until this device actually
    // views a message or an authoritative fully-read marker arrives.
    if (rawFull == null &&
        p.seen == null &&
        p.fullyRead == w.fullyRead &&
        w.index(rawRead) >= 0) {
      full = _later(w, rawRead, p.fullyRead);
    }
    if (rawFull != null &&
        rawFull == raw?.latestEventId &&
        w.index(rawFull) < 0) {
      w.unreadStart = w.items.length;
      _put(
        room,
        _copy(
          p,
          fullyRead: rawFull,
          clearedLatest: rawFull,
          range: (older: 0, from: null),
        ),
        notify: notify,
      );
      return;
    }
    final baseFull = full;
    final viewed = p.viewed.toSet();
    final remoteRead = w.index(w.read) < 0 && w.index(rawRead) >= 0
        ? rawRead
        : _later(w, w.read, rawRead);
    // Honor another device's private progress without republishing it as this
    // device's public receipt. A seen receipt acknowledges its target, not gaps.
    if (remoteRead != null && w.index(remoteRead) >= 0) viewed.add(remoteRead);
    final start = w.index(full);
    final countAnchored =
        (start >= 0 || w.readStartKnown) && w.hasCountAnchor(raw ?? w.room, p);
    final older = countAnchored ? 0 : p.olderUnread;
    var fullIndex = start;
    if (start >= 0 || w.readStartKnown) {
      for (var i = start + 1; i < w.items.length; i++) {
        final item = w.items[i];
        if (!item.own &&
            item.counted &&
            (!item.readable || !viewed.contains(item.id))) {
          break;
        }
        fullIndex = i;
      }
      if (fullIndex >= 0) {
        for (var i = fullIndex; i > start; i--) {
          final candidate = persistableTimelineIdentity(w.items[i].id);
          if (candidate != null) {
            full = candidate;
            break;
          }
        }
      }
      if (countAnchored) w.unreadStart = fullIndex + 1;
    }
    // Retain only sparse IDs in the bounded window. The SDK adapter cannot
    // expose events older than this tail; durable frontiers remain independent.
    final ids = w.items.map((m) => m.id).toSet();
    viewed.removeWhere((id) => ids.contains(id) && w.index(id) <= fullIndex);
    while (viewed.length > 1000) {
      viewed.remove(viewed.first);
    }
    final locallyAdvancedFull = full != baseFull && p.seen != null;
    final allViewed =
        older == 0 &&
        w.items.isNotEmpty &&
        w.items.every(
          (m) =>
              !m.counted || w.index(m.id) <= fullIndex || viewed.contains(m.id),
        );
    final completeTail =
        raw?.latestEventId == w.items.lastOrNull?.id ||
        raw?.latestEventId == null && full == w.items.lastOrNull?.id;
    final next = _copy(
      p,
      fullyRead: full,
      viewed: viewed.toList(),
      clearedLatest: allViewed && completeTail
          ? persistableTimelineIdentity(raw?.latestEventId ?? w.items.last.id)
          : null,
      range: countAnchored
          ? (
              older: 0,
              from: w.unreadStart < w.items.length
                  ? persistableTimelineIdentity(w.items[w.unreadStart].id)
                  : null,
            )
          : null,
      pending: p.pending || locallyAdvancedFull,
    );
    _put(room, next, notify: notify);
  }

  bool locallyViewed(String room, String event) {
    final p = _progress[room], w = _windows[room];
    if (p == null) return false;
    if ((_viewedSets[p] ??= p.viewed.toSet()).contains(event) ||
        p.fullyRead == event ||
        p.seen == event) {
      return true;
    }
    if (w == null) return false;
    final i = w.index(event), full = w.index(p.fullyRead);
    return i >= 0 && full >= i;
  }

  /// The thread pane completed dwell/coverage for this message. Share only
  /// that sparse observation; its ordering cannot advance a room receipt or
  /// replace the main/history window. Notifications and badges can then agree
  /// that this particular event was seen without swallowing an unread gap.
  void recordThreadViewed(String room, ChatMessage message) {
    final event = message.eventId;
    if (event != null && !timelineIdentityBounds.accepts(event)) {
      _rejectIdentity();
      return;
    }
    final raw = _rooms[room];
    if (event == null ||
        message.kind == MessageKind.missingKeys ||
        raw == null ||
        locallyViewed(room, event)) {
      return;
    }
    final current = _windows[room]?.items
        .where((item) => item.id == event)
        .firstOrNull;
    if (current != null &&
        current.content != Object.hash(message.body, message.kind)) {
      return;
    }
    final progress =
        _progress[room] ??
        RoomReadProgress(
          fullyRead:
              persistableTimelineIdentity(raw.fullyReadEventId) ??
              persistableTimelineIdentity(raw.readEventId),
          olderUnread: raw.unreadCount,
        );
    final viewed = [...progress.viewed, event];
    _put(
      room,
      _copy(
        progress,
        viewed: viewed
            .skip((viewed.length - 1000).clamp(0, viewed.length))
            .toList(),
      ),
    );
  }

  bool needsSeenUpdate(String room, String event) {
    if (!timelineIdentityBounds.accepts(event)) {
      return false;
    }
    final historical = _historyWindows[room];
    if (historical?.threaded == true) return false;
    final w = historical ?? _windows[room], p = _progress[room];
    if (historical != null &&
        p != null &&
        p.seen != null &&
        historical.index(p.seen) < 0) {
      return false;
    }
    if (w == null || p == null || w.index(event) < 0) return false;
    return p.seen == null ||
        (w.index(p.seen) >= 0 && w.index(event) > w.index(p.seen)) ||
        w.index(p.seen) < 0;
  }

  bool recordVisible(String room, MessageVisibility slice) {
    if (!timelineIdentityBounds.accepts(slice.eventId)) {
      _rejectIdentity();
      return false;
    }
    final historical = _historyWindows[room];
    final w = historical ?? _windows[room];
    if (w != null && !_progress.containsKey(room)) {
      final raw = _rooms[room] ?? w.room;
      final initial = _initialProgress(w, raw, historical: historical != null);
      _put(
        room,
        historical == null ? _placeUnreadRange(w, null, raw, initial) : initial,
      );
    }
    final p = _progress[room];
    if (w == null ||
        p == null ||
        locallyViewed(room, slice.eventId) &&
            !needsSeenUpdate(room, slice.eventId)) {
      return false;
    }
    final i = w.index(slice.eventId);
    if (i < 0 ||
        !w.items[i].readable ||
        slice.to <= slice.from ||
        slice.content != null && slice.content != w.items[i].content) {
      return false;
    }
    final key = (room, slice.eventId);
    final previous = _coverage[key];
    final intervals = previous?.$1 == slice.layout
        ? previous!.$2
        : <(double, double)>[];
    intervals.add((slice.from.clamp(0, 1), slice.to.clamp(0, 1)));
    intervals.sort((a, b) => a.$1.compareTo(b.$1));
    final merged = <(double, double)>[];
    for (final range in intervals) {
      if (merged.isNotEmpty && range.$1 <= merged.last.$2 + .01) {
        merged[merged.length - 1] = (
          merged.last.$1,
          math.max(merged.last.$2, range.$2),
        );
      } else {
        merged.add(range);
      }
    }
    _coverage[key] = (slice.layout, merged);
    if (merged.length != 1 ||
        merged.single.$1 > .05 ||
        merged.single.$2 < .95) {
      return false;
    }
    _coverage.remove(key);
    if (historical != null) {
      // Without a common ordering fence, an old context must not replace the
      // latest seen receipt or imply that the omitted gap was read.
      final viewed = {...p.viewed, slice.eventId}.toList();
      final canAdvance =
          !historical.threaded &&
          (p.seen == null || historical.index(p.seen) >= 0);
      return _put(
        room,
        _copy(
          p,
          viewed: viewed
              .skip((viewed.length - 1000).clamp(0, viewed.length))
              .toList(),
          seen: canAdvance ? _later(historical, p.seen, slice.eventId) : null,
          pending: p.pending || canAdvance,
        ),
      );
    }
    // A pending position may have fallen out of the bounded tail while offline.
    // Keep the latest actually viewed candidate; the SDK prevents wire-level
    // receipt rewinds even when Dart no longer has both events for comparison.
    final seen = w.index(p.seen) < 0
        ? slice.eventId
        : _later(w, p.seen, slice.eventId);
    final viewed = [...p.viewed, slice.eventId];
    final admitted = _put(
      room,
      _copy(
        p,
        seen: seen,
        viewed: viewed.skip(math.max(0, viewed.length - 1000)).toList(),
        pending: true,
        reminder: p.reminder == true || _rooms[room]?.markedUnread == true
            ? false
            : null,
        reminderPending:
            p.reminder == true || _rooms[room]?.markedUnread == true
            ? true
            : null,
      ),
      notify: false,
    );
    if (!admitted) {
      notifyListeners();
      return false;
    }
    _reconcile(room, notify: false);
    notifyListeners();
    return true;
  }

  void clearReminderWhenViewed(String room) {
    final p = _progress[room];
    if (p != null &&
        (p.reminder == true || _rooms[room]?.markedUnread == true)) {
      _put(room, _copy(p, reminder: false, reminderPending: true));
    }
  }

  void markRead(ChatRoom room) {
    final latest = persistableTimelineIdentity(room.latestEventId);
    final previous = _progress[room.id] ?? const RoomReadProgress();
    final clearReminder = room.markedUnread || previous.reminder == true;
    if (latest == null &&
        (!clearReminder || room.unreadCount > 0 || room.mentionCount > 0)) {
      throw const ChatFailure(
        'The latest message is unavailable. Open the room and try again.',
      );
    }
    final next = latest == null
        ? _copy(previous, reminder: false, reminderPending: true)
        : RoomReadProgress(
            seen: latest,
            fullyRead: latest,
            clearedLatest: latest,
            pending: true,
            reminder: clearReminder ? false : previous.reminder,
            reminderPending: clearReminder || previous.reminderPending,
          );
    if (!_put(room.id, next, notify: false)) {
      throw const ChatFailure(
        'Local read tracking is full. Sync pending progress and try again.',
      );
    }
    if (latest != null) {
      _countsAtClear[room.id] = _sdkCounts(_rooms[room.id] ?? room);
    }
    final window = _windows[room.id];
    if (latest != null && window != null && window.index(latest) < 0) {
      _windows.remove(room.id);
    }
    notifyListeners();
  }

  void remind(String room) {
    final p = _progress[room] ?? const RoomReadProgress();
    if (!_put(room, _copy(p, reminder: true, reminderPending: true))) {
      throw const ChatFailure(
        'Local read tracking is full. Sync pending progress before marking another room unread.',
      );
    }
  }

  void sharePreferenceChanged() {
    for (final room in _progress.keys.toList()) {
      final p = _progress[room]!;
      if (p.seen != null) _put(room, _copy(p, pending: true), notify: false);
    }
    notifyListeners();
  }

  void acknowledge(
    String room,
    RoomReadProgress submitted, {
    bool read = true,
    bool reminder = true,
  }) {
    // New visibility can arrive during the request. Never clear its newer work.
    final current = _progress[room];
    if (identical(current, submitted)) {
      _put(
        room,
        _copy(
          current!,
          pending: read ? false : current.pending,
          reminderPending: reminder ? false : current.reminderPending,
        ),
      );
    }
  }

  String? firstUnread(String room) {
    final w = _windows[room];
    if (w == null || _clearedThroughLatest(_rooms[room] ?? w.room, w)) {
      return null;
    }
    return w.items
        .skip(w.unreadStart)
        .where((m) => m.counted && !locallyViewed(room, m.id))
        .firstOrNull
        ?.id;
  }

  List<String> viewedEvents(String room) => {
    ...?_progress[room]?.viewed,
    if (_progress[room]?.seen case final String id) id,
    if (_progress[room]?.fullyRead case final String id) id,
    ...?_windows[room]?.items
        .where((m) => locallyViewed(room, m.id))
        .map((m) => m.id),
  }.toList();

  /// The room's latest event while the room is read through it, here or on
  /// another device, so its earlier main-timeline messages are read too.
  String? readThroughLatest(String room) {
    final raw = _rooms[room];
    return raw != null && _clearedThroughLatest(raw, _windows[room])
        ? persistableTimelineIdentity(raw.latestEventId)
        : null;
  }

  bool _clearedThroughLatest(ChatRoom room, _Window? w) {
    final latest = room.latestEventId;
    if (latest == null ||
        (latest != room.fullyReadEventId &&
            latest != _progress[room.id]?.clearedLatest)) {
      return false;
    }
    if (w == null) return true;
    final i = w.index(latest);
    return i < 0 || i == w.items.length - 1;
  }

  ChatRoom project(ChatRoom room) {
    final p = _progress[room.id];
    if (p == null) return room;
    final w = _windows[room.id];
    var unread = room.unreadCount,
        notifications = room.notificationCount,
        mentions = room.mentionCount;
    if (_clearedThroughLatest(room, w)) {
      unread = notifications = mentions = 0;
    } else if (w != null && w.items.isNotEmpty) {
      final fullIndex = w.index(p.fullyRead);
      final tail = _tail(w, room);
      final unreadItems = w.items
          .skip(w.unreadStart)
          .where((m) => m.counted && !locallyViewed(room.id, m.id))
          .toList();
      // A known fully-read anchor and a complete tail give exact local counts,
      // even while the SDK/server is still echoing pre-read counts.
      if ((fullIndex >= 0 || w.readStartKnown) &&
          w.hasCountAnchor(room, p) &&
          w.containsTail(tail)) {
        unread = unreadItems.length;
        notifications = unreadItems.where((m) => m.notifiable).length;
        mentions = unreadItems.where((m) => m.highlighted).length;
      } else {
        final newlyViewed = w.items
            .skip(w.sdkStart(tail))
            .where((m) => m.counted && locallyViewed(room.id, m.id))
            .toList();
        unread = math.max(
          math.max(0, unread - newlyViewed.length),
          w.index(p.unreadFrom) >= 0
              ? p.olderUnread + unreadItems.length
              : math.max(p.olderUnread, unreadItems.length),
        );
        notifications = math.max(
          0,
          notifications - newlyViewed.where((m) => m.notifiable).length,
        );
        mentions = math.max(
          0,
          mentions - newlyViewed.where((m) => m.highlighted).length,
        );
      }
    }
    final cleared = p.clearedLatest;
    final baseline = _countsAtClear[room.id];
    if (baseline != null &&
        cleared != null &&
        p.fullyRead == cleared &&
        (w == null || w.items.lastOrNull?.id == cleared) &&
        (room.latestEventId == null ||
            room.latestEventId == cleared ||
            room.latestEventId != room.fullyReadEventId)) {
      if (room.latestEventId == null && room.readEventId != cleared) {
        // Losing the preview does not invalidate a completed local read. Until
        // the SDK receipt catches up, only growth beyond that clear is new.
        unread = notifications = mentions = 0;
      }
      unread = math.max(unread, room.unreadCount - baseline.unread);
      notifications = math.max(
        notifications,
        room.notificationCount - baseline.notifications,
      );
      mentions = math.max(mentions, room.mentionCount - baseline.mentions);
      // A positive count at a different, unseen tail cannot consist entirely
      // of messages in the old window, even if a receipt echo was coalesced.
      if (room.unreadCount > 0 &&
          room.latestEventId != null &&
          room.latestEventId != cleared &&
          room.latestEventId != room.readEventId &&
          !locallyViewed(room.id, room.latestEventId!)) {
        unread = math.max(unread, 1);
      }
    }
    return room.withReadCounts(
      unread: unread,
      notifications: math.min(notifications, unread),
      mentions: math.min(mentions, unread),
      reminder: p.reminder ?? room.markedUnread,
    );
  }

  void forget(String room) {
    _removeProgress(room);
    _capacityLimited = false;
    _identityLimited = false;
    _windows.remove(room);
    _historyWindows.remove(room);
    _rooms.remove(room);
    _coverage.removeWhere((key, _) => key.$1 == room);
    notifyListeners();
  }

  void _rejectIdentity({bool notify = true}) {
    final changed = !_identityLimited;
    _identityLimited = true;
    if (notify && changed) notifyListeners();
  }
}
