import 'dart:async';

import 'package:flutter/foundation.dart';

import '../platform/desktop_services.dart';
import 'account_backend.dart';
import 'models.dart';
import 'chat_controller.dart';
import 'thread_backend.dart';

class NotificationCoordinator {
  NotificationCoordinator(
    this.controller, {
    this.desktop = const DesktopServices(),
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now;
  final ChatController controller;
  final DesktopServices desktop;
  final DateTime Function() _now;
  final status = ValueNotifier(const DesktopStatus());
  final notice = ValueNotifier<String?>(null);
  final _seen = <String>{};
  final _pending = <String, IncomingMessageNotification>{};
  final _timers = <String, Timer>{};
  final _opens = <({Map<dynamic, dynamic> action, int navigation})>[];
  StreamSubscription<IncomingMessageNotification>? _messages;
  StreamSubscription<Map<dynamic, dynamic>>? _events;
  bool _focused = false, _disposed = false, _ready = false;
  bool _quitting = false;
  int? _startupOpenNavigation;
  Set<String> _knownRooms = {};
  final _departedRooms = <String>{};
  NotificationBackend? get source => controller.backend is NotificationBackend
      ? controller.backend as NotificationBackend
      : null;

  Future<void> start() async {
    if (source == null) return;
    final navigation = controller.navigationIntent;
    controller.rooms.addListener(_roomsChanged);
    controller.selection.addListener(_viewChanged);
    controller.viewAtLiveEnd.addListener(_viewChanged);
    controller.conversationObscured.addListener(_viewChanged);
    controller.reads.addListener(_readsChanged);
    _messages = source!.watchNotifications().listen(
      _incoming,
      onError: (Object _) {
        if (!_disposed) {
          notice.value =
              'Notifications disconnected. Restart Bloat to reconnect them.';
        }
      },
    );
    _events = desktop.events.listen((event) {
      if (event['type'] == 'focus') {
        _focused = event['focused'] == true;
        _viewChanged();
        if (_focused) unawaited(refresh().catchError(_nativeError));
      } else if (event['type'] == 'opensAvailable') {
        if (!_ready) {
          // A new click while native startup is pending is newer than the
          // launch-time queue, and owns its own navigation fence.
          _startupOpenNavigation = controller.navigationIntent;
        } else {
          unawaited(_takeOpens().catchError(_nativeError));
        }
      }
    }, onError: (Object _) {});
    try {
      await desktop.invoke<void>('account', {
        'id': source!.notificationAccountId,
      });
      if (_disposed) return;
      await refresh();
      _ready = true;
      _viewChanged();
      await _takeOpens(navigation: _startupOpenNavigation ?? navigation);
    } catch (_) {
      if (!_disposed) notice.value = 'Could not connect to macOS notifications. Check notification settings.';
    }
  }

  Future<void> refresh() async {
    final next = await desktop.status();
    if (_disposed) return;
    _applyStatus(next);
    _focused = next.focused;
    _viewChanged();
    _roomsChanged();
  }

  Future<void> pauseForQuit() async {
    if (_disposed || _quitting) return;
    _quitting = true;
    _cancelPending();
    _badgeTimer?.cancel();
    _badgeTimer = null;
    if (source == null) return;
    try {
      await desktop.invoke<void>('suspendNotifications', {'suspended': true});
    } catch (error) {
      _nativeError(error);
    }
  }

  Future<void> resumeAfterQuit() async {
    if (_disposed || !_quitting) return;
    if (source != null) {
      try {
        await desktop.invoke<void>('suspendNotifications', {
          'suspended': false,
        });
      } catch (error) {
        _nativeError(error);
      }
    }
    _quitting = false;
    _roomsChanged();
  }

  void _applyStatus(DesktopStatus next) {
    final previous = status.value.preferences;
    status.value = next;
    if (!next.preferences.enabled ||
        !next.authorized ||
        next.preferences.mentionsOnly && !previous.mentionsOnly) {
      // A mixed coalesced bucket may contain an older highlight but the body
      // of a newer ordinary message. Do not reinterpret it under stricter rules.
      _cancelPending();
    }
  }

  void _nativeError(Object error) {
    if (!_disposed) {
      notice.value = 'Could not refresh desktop notification settings.';
    }
  }

  Future<void> preferences(
    NotificationPreferences value, {
    bool requestPermission = false,
  }) async {
    if (requestPermission && value.enabled) {
      await desktop.requestNotifications();
    }
    final next = await desktop.savePreferences(value);
    if (_disposed) return;
    _applyStatus(next);
    _roomsChanged();
  }

  void _incoming(IncomingMessageNotification event) {
    if (_disposed || _quitting || !_ready || !_seen.add(event.eventId)) return;
    while (_seen.length > 512) {
      _seen.remove(_seen.first);
    }
    final age = _now().difference(event.timestamp);
    if (_departedRooms.contains(event.roomId) ||
        event.senderId == controller.backend.userId ||
        age > const Duration(minutes: 2) ||
        age < const Duration(minutes: -1) ||
        !status.value.preferences.enabled ||
        !status.value.authorized ||
        (status.value.preferences.mentionsOnly && !event.highlighted) ||
        _viewing(event) ||
        controller.reads.locallyViewed(event.roomId, event.eventId)) {
      return;
    }
    // Keep independently visible conversations separate while coalescing.
    // A main-room message must not replace a pending hidden thread mention
    // and then drop the entire bucket when the main room gains focus.
    final target = _visibilityTarget(event);
    final previous = _pending.remove(target);
    _pending[target] = IncomingMessageNotification(
      roomId: event.roomId,
      eventId: event.eventId,
      roomName: event.roomName,
      senderId: event.senderId,
      senderName: event.senderName,
      body: event.body,
      authenticity: event.authenticity,
      timestampKnown: event.timestampKnown,
      timestamp: event.timestamp,
      noisy: event.noisy || (previous?.noisy ?? false),
      highlighted: event.highlighted || (previous?.highlighted ?? false),
      threadRootId: event.threadRootId,
    );
    _timers[target]?.cancel();
    _timers[target] = Timer(
      const Duration(milliseconds: 350),
      () => unawaited(_deliver(target)),
    );
  }

  // A room's live end contains only main-timeline messages. Thread replies
  // require their own actual read coverage, including when both panes are open.
  // An undecrypted notification has unknown threading and is not readable yet.
  bool _viewing(IncomingMessageNotification event) =>
      event.threadRootId == null &&
      event.body != null &&
      _focused &&
      controller.viewAtLiveEnd.value &&
      !controller.conversationObscured.value &&
      controller.selection.value?.id == event.roomId;
  String _visibilityTarget(IncomingMessageNotification event) =>
      conversationKey(
        event.roomId,
        event.threadRootId ?? (event.body == null ? '' : null),
      );

  Future<void> _deliver(String target) async {
    _timers.remove(target);
    final event = _pending.remove(target);
    if (_disposed ||
        _quitting ||
        event == null ||
        _departedRooms.contains(event.roomId) ||
        _viewing(event) ||
        controller.reads.locallyViewed(event.roomId, event.eventId) ||
        !status.value.preferences.enabled ||
        !status.value.authorized ||
        status.value.preferences.mentionsOnly && !event.highlighted) {
      return;
    }
    try {
      await desktop.invoke<bool>('deliver', {
        'account': source!.notificationAccountId,
        'room': event.roomId,
        'event': event.eventId,
        'visibilityTarget': _visibilityTarget(event),
        'title': '${event.senderName} — ${event.roomName}',
        'body': event.authenticity.warning == null
            ? (event.body ?? 'New encrypted message')
            : '${event.authenticity.warning}. ${event.body ?? 'Open the conversation to review this message.'}',
        'noisy': event.noisy,
      });
    } catch (_) {
      if (!_disposed) notice.value = 'macOS could not deliver a notification. Check notification settings.';
    }
  }

  void _viewChanged() {
    if (_disposed || source == null) return;
    unawaited(
      desktop
          .invoke<void>('view', {
            'room': controller.selection.value?.id,
            'latest':
                controller.viewAtLiveEnd.value &&
                !controller.conversationObscured.value,
          })
          .catchError((Object _) {}),
    );
    _readsChanged();
  }

  final _cleared = <String, Set<String>>{};
  Timer? _clearTimer, _badgeTimer;
  void _readsChanged() {
    if (_disposed || source == null) return;
    for (final entry in _pending.entries.toList()) {
      final pending = entry.value;
      if (controller.reads.locallyViewed(pending.roomId, pending.eventId)) {
        _pending.remove(entry.key);
        _timers.remove(entry.key)?.cancel();
      }
    }
    _clearTimer ??= Timer(const Duration(milliseconds: 40), () {
      _clearTimer = null;
      _clearViewedEvents();
    });
  }

  void _clearViewedEvents() {
    if (_disposed || source == null) return;
    for (final room in controller.reads.progress.keys) {
      final known = _cleared.putIfAbsent(room, () => <String>{});
      final events = controller.reads
          .viewedEvents(room)
          .where((id) => !known.contains(id))
          .toList();
      if (events.isEmpty) continue;
      known.addAll(events);
      while (known.length > 1000) {
        known.remove(known.first);
      }
      unawaited(
        desktop
            .invoke<void>('clearEvents', {'room': room, 'events': events})
            .catchError((Object _) {
              known.removeAll(events);
            }),
      );
    }
  }

  void _roomsChanged() {
    if (_disposed || _quitting || source == null) return;
    final joined = controller.rooms.value.map((room) => room.id).toSet();
    for (final room in _knownRooms.difference(joined)) {
      _departedRooms.add(room);
      for (final key
          in _pending.entries
              .where((entry) => entry.value.roomId == room)
              .map((entry) => entry.key)
              .toList()) {
        _timers.remove(key)?.cancel();
        _pending.remove(key);
      }
      unawaited(
        desktop
            .invoke<void>('clearRoom', {'room': room})
            .catchError((Object _) {}),
      );
    }
    _departedRooms.removeAll(joined);
    _knownRooms = joined;
    _badgeTimer ??= Timer(const Duration(milliseconds: 40), () {
      _badgeTimer = null;
      if (_disposed || _quitting) return;
      final count = controller.rooms.value.fold<int>(
        0,
        (sum, room) =>
            sum +
            (status.value.preferences.mentionsOnly
                ? room.mentionCount
                : room.notificationCount),
      );
      unawaited(
        desktop
            .invoke<void>('badge', {'count': count})
            .catchError((Object _) {}),
      );
    });
    _routeOpens();
  }

  Future<void> _takeOpens({int? navigation}) async {
    if (_disposed || !_ready) return;
    final intent = navigation ?? controller.navigationIntent;
    final actions = await desktop.invoke<List>('takeOpens') ?? [];
    if (_disposed || intent != controller.navigationIntent) return;
    _opens.addAll(
      actions
          .whereType<Map>()
          .where((action) => action['account'] == source!.notificationAccountId)
          .map((action) => (action: action, navigation: intent)),
    );
    if (_opens.length > 32) _opens.removeRange(0, _opens.length - 32);
    _routeOpens();
  }

  /// Replay a click held during quit even if no new room snapshot arrives.
  void resumePendingOpens() => _routeOpens();

  void _routeOpens() {
    if (_opens.isEmpty || _disposed || controller.preparingShutdown) return;
    final pending = _opens.last;
    if (pending.navigation != controller.navigationIntent) {
      _opens.clear();
      return;
    }
    final action = pending.action;
    final room = controller.rooms.value
        .where((room) => room.id == action['room'])
        .firstOrNull;
    if (room == null) {
      return; // Cached room list may arrive after a cold-start click.
    }
    _opens.clear();
    controller.notificationEvent.value = action['event'] as String?;
    final event = action['event'] as String?;
    unawaited(
      event == null
          ? controller.selectRoom(room)
          : controller.showMessageInConversation(room, event),
    );
  }

  void _cancelPending() {
    for (final timer in _timers.values) {
      timer.cancel();
    }
    _timers.clear();
    _pending.clear();
  }

  Future<void> dispose({bool logout = false}) async {
    if (_disposed) return;
    _disposed = true;
    _cancelPending();
    _clearTimer?.cancel();
    _badgeTimer?.cancel();
    controller.rooms.removeListener(_roomsChanged);
    controller.selection.removeListener(_viewChanged);
    controller.viewAtLiveEnd.removeListener(_viewChanged);
    controller.conversationObscured.removeListener(_viewChanged);
    controller.reads.removeListener(_readsChanged);
    await _messages?.cancel();
    await _events?.cancel();
    try {
      if (logout) {
        try {
          await desktop.invoke<void>('clearAll');
        } finally {
          await desktop.invoke<void>('account', {'id': null});
        }
      }
    } finally {
      status.dispose();
      notice.dispose();
    }
  }
}
