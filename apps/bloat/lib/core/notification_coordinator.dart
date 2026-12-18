import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';

import '../platform/desktop_services.dart';
import 'account_backend.dart';
import 'models.dart';
import 'chat_controller.dart';
import 'thread_backend.dart';

String _notificationTitle(String sender, String room) {
  const maxBytes = 8192;
  final title = '$sender — $room';
  if (title.length * 3 <= maxBytes) return title;
  var bytes = 0;
  var codeUnits = 0;
  for (final rune in title.runes) {
    bytes += switch (rune) {
      <= 0x7f => 1,
      <= 0x7ff => 2,
      <= 0xffff => 3,
      _ => 4,
    };
    if (bytes > maxBytes) return title.substring(0, codeUnits);
    codeUnits += rune > 0xffff ? 2 : 1;
  }
  return title;
}

/// Wait for a short pause, but still notify during sustained activity.
class _NotificationBurst {
  _NotificationBurst(this.deliver) {
    _deadline = Timer(const Duration(seconds: 2), _finish);
  }

  final void Function() deliver;
  late final Timer _deadline;
  Timer? _quiet;

  void extend() {
    _quiet?.cancel();
    _quiet = Timer(const Duration(milliseconds: 350), _finish);
  }

  void _finish() {
    cancel();
    deliver();
  }

  void cancel() {
    _deadline.cancel();
    _quiet?.cancel();
  }
}

class NotificationCoordinator {
  NotificationCoordinator(
    this.controller, {
    this.desktop = const DesktopServices(),
    this.onVerificationRequests,
    this.windowFocused,
  });
  final ChatController controller;
  final DesktopServices desktop;

  /// Opens this account's pending verification requests, from a click on
  /// their card.
  final VoidCallback? onVerificationRequests;

  /// Whether a Bloat window has focus. Without it, this account's own focus
  /// is used, which is false whenever another account is active.
  final bool Function()? windowFocused;

  /// The routing target of the verification request card, which no room ID
  /// can equal: room IDs start with `!`.
  static const verificationTarget = 'verification-requests';

  /// Prefixes the card's marker. Request IDs restart with each process, and
  /// macOS and Windows remember posted markers across launches, so a later
  /// request reusing an ID would otherwise never be shown.
  static final _run = [for (var i = 0; i < 8; i++) Random.secure().nextInt(256)]
      .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
      .join();

  /// Pending request IDs, null until notifications are ready.
  Set<String>? _offers;
  final status = ValueNotifier(const DesktopStatus());
  final notice = ValueNotifier<String?>(null);
  final _seen = <String>{};
  final _pending = <String, IncomingMessageNotification>{};
  final _timers = <String, _NotificationBurst>{};
  final _opens =
      <({Map<dynamic, dynamic> action, int navigation, int edits})>[];
  StreamSubscription<IncomingMessageNotification>? _messages;
  StreamSubscription<DesktopEvent>? _events;
  bool _focused = false, _disposed = false, _ready = false, _started = false;
  Future<void>? _refreshing;
  Timer? _startupRetry;
  bool _startupOpensPending = false;
  int _focusRevision = 0;
  bool _quitting = false;
  ChatController? _pane;
  Set<String>? _nativeTargets;
  int? _startupOpenNavigation;
  int? _startupOpenEdits;
  Set<String> _knownRooms = {};
  final _departedRooms = <String>{};
  Set<String> _mutedRooms = {};
  NotificationBackend? get source => controller.backend is NotificationBackend
      ? controller.backend as NotificationBackend
      : null;

  List<Listenable> _viewSignals(ChatController pane) => [
    pane.selection,
    pane.timeline,
    pane.viewAtLiveEnd,
    pane.visibility,
  ];
  List<Listenable> get _sidebarSignals => [
    controller.threadSidebarOpen,
    controller.inspectorPage,
    controller.threadSidebarPage,
    controller.threadTargetRoot,
  ];

  void _paneChanged() {
    if (_pane case final previous?) {
      for (final signal in _viewSignals(previous)) {
        signal.removeListener(_viewChanged);
      }
    }
    _pane = controller.threadPanel.value;
    if (_pane case final pane?) {
      for (final signal in _viewSignals(pane)) {
        signal.addListener(_viewChanged);
      }
    }
    _viewChanged();
  }

  Future<void> start() async {
    if (_disposed || source == null) return;
    if (_started) return refresh();
    _started = true;
    _startupOpensPending = true;
    _startupOpenNavigation = controller.navigationIntent;
    _startupOpenEdits = controller.composerEditRevision;
    controller.rooms.addListener(_roomsChanged);
    for (final signal in [..._viewSignals(controller), ..._sidebarSignals]) {
      signal.addListener(_viewChanged);
    }
    controller.threadPanel.addListener(_paneChanged);
    _paneChanged();
    controller.conversationObscured.addListener(_viewChanged);
    controller.reads.addListener(_readsChanged);
    controller.verificationOffers.addListener(_offersChanged);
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
      if (event is DesktopFocusChanged) {
        _focusRevision++;
        _focused = event.focused;
        _viewChanged();
        if (_focused) unawaited(refresh().catchError(_nativeError));
      } else if (event is NotificationActionsAvailable) {
        if (!_ready && event.newAction) {
          // A new click while native startup is pending is newer than the
          // launch-time queue, and owns its own navigation fence.
          _startupOpenNavigation = controller.navigationIntent;
          _startupOpenEdits = controller.composerEditRevision;
        } else if (_ready) {
          unawaited(_takeOpens().catchError(_nativeError));
        }
      }
    }, onError: (Object _) {});
    try {
      await refresh();
    } catch (_) {
      if (!_disposed) {
        notice.value = 'Could not connect to desktop notifications. Retrying automatically.';
      }
    }
  }

  Future<void> refresh() {
    // Only startup needs one owner for registration and queued click draining.
    // An established account must still refresh status while an older native
    // preference repair is pending; the router owns those revision fences.
    if (_ready && !_startupOpensPending) return _refresh();
    return _refreshing ??= _refresh().whenComplete(() {
      _refreshing = null;
    });
  }

  Future<void> _refresh() async {
    if (_disposed) return;
    try {
      await _refreshStatus();
    } catch (_) {
      if (_started &&
          (!_ready || _startupOpensPending) &&
          !_disposed &&
          !_quitting) {
        _startupRetry ??= Timer(const Duration(seconds: 5), () {
          _startupRetry = null;
          if (!_disposed && !_quitting) {
            unawaited(refresh().catchError(_nativeError));
          }
        });
      }
      rethrow;
    }
  }

  Future<void> _refreshStatus() async {
    final initializing = _started && !_ready;
    if (initializing) {
      await desktop.invoke<void>('account', {
        'id': source!.notificationAccountId,
      });
      if (_disposed) return;
    }
    final focusRevision = _focusRevision;
    final next = await desktop.status();
    if (_disposed) return;
    _applyStatus(next);
    if (initializing) {
      _ready = true;
      _startupRetry?.cancel();
      _startupRetry = null;
      notice.value = null;
    }
    // A queued status reply cannot undo a newer native focus transition.
    if (focusRevision == _focusRevision) _focused = next.focused;
    _viewChanged();
    _readsChanged();
    _roomsChanged();
    _offersChanged();
    if (_startupOpensPending) {
      await _takeOpens(
        navigation: _startupOpenNavigation,
        edits: _startupOpenEdits,
      );
      if (_disposed) return;
      _startupOpensPending = false;
      _startupRetry?.cancel();
      _startupRetry = null;
      notice.value = null;
    }
  }

  Future<void> pauseForQuit() async {
    if (_disposed || _quitting) return;
    _quitting = true;
    _startupRetry?.cancel();
    _startupRetry = null;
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
    if (_started && (!_ready || _startupOpensPending)) {
      unawaited(refresh().catchError(_nativeError));
    }
    _roomsChanged();
  }

  void _applyStatus(DesktopStatus next) {
    final previous = status.value.preferences;
    status.value = next;
    if (!next.preferences.enabled ||
        !next.canAttemptDelivery ||
        next.preferences.mentionsOnly && !previous.mentionsOnly) {
      // A mixed coalesced bucket may contain an older highlight but the body
      // of a newer ordinary message. Do not reinterpret it under stricter rules.
      _cancelPending();
    }
  }

  /// Publish account policy as soon as it changes, independently of persistence
  /// and OS status queries. Settings must describe the policy used by posts.
  void updateEffectivePreferences(NotificationPreferences preferences) {
    if (_disposed) return;
    final current = status.value;
    _applyStatus(
      DesktopStatus(
        permission: current.permission,
        preferences: preferences,
        focused: current.focused,
        alerts: current.alerts,
        sound: current.sound,
        badge: current.badge,
      ),
    );
    _roomsChanged();
  }

  void _nativeError(Object error) {
    if (!_disposed) {
      notice.value = 'Could not refresh desktop notification settings.';
    }
  }

  Future<void> requestPermission() async {
    final next = await desktop.requestNotifications();
    if (_disposed) return;
    _applyStatus(next);
    _roomsChanged();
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
    if (event.threadRootId case final root?) {
      controller.rememberThreadTarget(event.roomId, event.eventId, root);
    }
    while (_seen.length > 512) {
      _seen.remove(_seen.first);
    }
    // The core filters sync backlog using server metadata. Display timestamps
    // must not drop live events when this computer's clock differs.
    if (_departedRooms.contains(event.roomId) ||
        _mutedRooms.contains(event.roomId) ||
        event.senderId == controller.backend.userId ||
        !status.value.preferences.enabled ||
        !status.value.canAttemptDelivery ||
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
    (_timers[target] ??= _NotificationBurst(
      () => unawaited(_deliver(target)),
    )).extend();
  }

  // Suppression follows displayed conversations independently of read dwell.
  // Matrix relationship metadata identifies the conversation independently of
  // whether the preview body has decrypted.
  Set<String> get _suppressedTargets {
    final targets = <String>{};
    if (controller.conversationObscured.value) return targets;
    void include(ChatController pane) {
      final room = pane.selection.value?.id, state = pane.timeline.value;
      if (room == null || !pane.viewAtLiveEnd.value) return;
      if (state.isThread &&
          (state.loading ||
              state.isHistorical ||
              state.canLoadNewer ||
              state.room?.id != room ||
              pane.visibility.value.roomId != room ||
              pane.visibility.value.generation != pane.timelineGeneration)) {
        return;
      }
      targets.add(conversationKey(room, state.threadRootId));
    }

    include(controller);
    final pane = _pane;
    if (pane != null &&
        controller.threadSidebarOpen.value &&
        controller.inspectorPage.value == ConversationInspectorPage.threads &&
        controller.threadSidebarPage.value == ThreadSidebarPage.thread &&
        pane.selection.value?.id == controller.selection.value?.id &&
        pane.timeline.value.threadRootId != null &&
        pane.timeline.value.threadRootId == controller.threadTargetRoot.value) {
      include(pane);
    }
    return targets;
  }

  bool _viewing(IncomingMessageNotification event) =>
      _focused && _suppressedTargets.contains(_visibilityTarget(event));
  String _visibilityTarget(IncomingMessageNotification event) =>
      conversationKey(event.roomId, event.threadRootId);

  Future<void> _deliver(String target) async {
    _timers.remove(target);
    final event = _pending.remove(target);
    if (_disposed ||
        _quitting ||
        event == null ||
        _departedRooms.contains(event.roomId) ||
        _mutedRooms.contains(event.roomId) ||
        _viewing(event) ||
        controller.reads.locallyViewed(event.roomId, event.eventId) ||
        !status.value.preferences.enabled ||
        !status.value.canAttemptDelivery ||
        status.value.preferences.mentionsOnly && !event.highlighted) {
      return;
    }
    try {
      await desktop.invoke<bool>('deliver', {
        'account': source!.notificationAccountId,
        'room': event.roomId,
        'event': event.eventId,
        'visibilityTarget': _visibilityTarget(event),
        // The native notification adapters accept at most 8192 UTF-8 bytes.
        'title': _notificationTitle(event.senderName, event.roomName),
        'body': event.authenticity.warning == null
            ? (event.body ?? 'New encrypted message')
            : '${event.authenticity.warning}. ${event.body ?? 'Open the conversation to review this message.'}',
        'noisy': event.noisy,
      });
    } catch (_) {
      if (!_disposed) {
        notice.value = 'Your desktop could not deliver a notification. Check notification settings.';
      }
    }
  }

  /// Posts one card per account when a verification request arrives while
  /// no Bloat window is focused; focused, the sidebar shows it. A newer
  /// request replaces the card, and it is withdrawn once none is pending. It
  /// never names the requester or a device (with several accounts and
  /// previews on, the router adds this account's ID to the title, as for
  /// messages), and with previews off it says only "Verification request".
  /// It is posted under the mentions-only setting too, as the request is
  /// addressed to this account.
  void _offersChanged() {
    if (_disposed || !_ready || source == null) return;
    final offers = {
      for (final offer in controller.verificationOffers.value) offer.id,
    };
    final previous = _offers;
    _offers = offers;
    if (offers.isEmpty) {
      // The first check also withdraws a card left by an earlier run.
      if (previous == null || previous.isNotEmpty) {
        unawaited(
          desktop
              .invoke<void>('clearRoom', {'room': verificationTarget})
              .catchError((Object _) {}),
        );
      }
      return;
    }
    final fresh = offers.difference(previous ?? const {});
    if (fresh.isEmpty ||
        _quitting ||
        (windowFocused?.call() ?? _focused) ||
        !status.value.preferences.enabled ||
        !status.value.canAttemptDelivery) {
      return;
    }
    unawaited(
      desktop
          .invoke<bool>('deliver', {
            'account': source!.notificationAccountId,
            'room': verificationTarget,
            'event': '$_run/${fresh.last}',
            'visibilityTarget': verificationTarget,
            'title': 'Verification request',
            'body':
                'A verification request is waiting. Review it in Bloat '
                'within ten minutes.',
            'genericBody': 'Verification request',
            'noisy': true,
          })
          .catchError((Object _) {
            if (!_disposed) {
              notice.value = 'Your desktop could not deliver a notification. Check notification settings.';
            }
            return null;
          }),
    );
  }

  void _viewChanged() {
    if (_disposed || source == null) return;
    final targets = _suppressedTargets;
    if (_ready && !setEquals(targets, _nativeTargets)) {
      _nativeTargets = targets;
      unawaited(
        desktop.invoke<void>('view', {'targets': targets.toList()}).catchError((
          Object _,
        ) {
          if (identical(_nativeTargets, targets)) _nativeTargets = null;
        }),
      );
    }
    // Once a focused conversation is displayed, discard its pending alert even
    // if the user hides it again before the delivery timer fires.
    if (_focused) {
      for (final target in targets) {
        _pending.remove(target);
        _timers.remove(target)?.cancel();
      }
    }
  }

  // Keep pending/successful clears for the current viewed set. Batch owners
  // prevent an older failure from undoing a newer clear of the same event.
  final _cleared = <String, Map<String, Object>>{};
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
    final progress = controller.reads.progress;
    _cleared.removeWhere((room, _) => !progress.containsKey(room));
    for (final room in progress.keys) {
      final viewed = controller.reads.viewedEvents(room).toSet();
      final known = _cleared.putIfAbsent(room, () => <String, Object>{});
      known.removeWhere((id, _) => !viewed.contains(id));
      final events = viewed.where((id) => !known.containsKey(id)).toList();
      if (events.isEmpty) continue;
      final batch = Object();
      for (final id in events) {
        known[id] = batch;
      }
      unawaited(
        desktop
            .invoke<void>('clearEvents', {'room': room, 'events': events})
            .catchError((Object _) {
              for (final id in events) {
                if (identical(known[id], batch)) known.remove(id);
              }
            }),
      );
    }
  }

  void _roomsChanged() {
    if (_disposed || _quitting || source == null) return;
    final joined = controller.rooms.value.map((room) => room.id).toSet();
    final muted = controller.rooms.value
        .where((room) => room.notificationMode == RoomNotificationMode.muted)
        .map((room) => room.id)
        .toSet();
    final departed = _knownRooms.difference(joined);
    _departedRooms.addAll(departed);
    // Confirmed SDK settings invalidate both main-room and thread alerts. Keep
    // seen markers so unmuting cannot replay messages received while muted.
    for (final room in {...departed, ...muted.difference(_mutedRooms)}) {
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
    _mutedRooms = muted;
    _badgeTimer ??= Timer(const Duration(milliseconds: 40), () {
      _badgeTimer = null;
      if (_disposed || _quitting) return;
      final count = controller.rooms.value.fold<int>(0, (sum, room) {
        if (room.notificationMode == RoomNotificationMode.muted) return sum;
        final mentionsOnly = status.value.preferences.mentionsOnly;
        final main = mentionsOnly ? room.mentionCount : room.notificationCount;
        return sum +
            main +
            (mentionsOnly
                ? room.threadMentionCount
                : room.threadNotificationCount);
      });
      unawaited(
        desktop
            .invoke<void>('badge', {'count': count})
            .catchError((Object _) {}),
      );
    });
    _routeOpens();
  }

  Future<void> _takeOpens({int? navigation, int? edits}) async {
    if (_disposed || !_ready) return;
    final intent = navigation ?? controller.navigationIntent;
    final editRevision = edits ?? controller.composerEditRevision;
    final actions = await desktop.invoke<List>('takeOpens') ?? [];
    if (_disposed ||
        intent != controller.navigationIntent ||
        editRevision != controller.composerEditRevision) {
      return;
    }
    _opens.addAll(
      actions
          .whereType<Map>()
          .where((action) => action['account'] == source!.notificationAccountId)
          .map(
            (action) =>
                (action: action, navigation: intent, edits: editRevision),
          ),
    );
    if (_opens.length > 32) _opens.removeRange(0, _opens.length - 32);
    _routeOpens();
  }

  /// Replay a click held during quit even if no new room snapshot arrives.
  void resumePendingOpens() => _routeOpens();

  void cancelPendingOpens() => _opens.clear();

  /// The application router has selected this account and owns the OS queue.
  void openNotification(Map<dynamic, dynamic> action) {
    if (_disposed || action['account'] != source?.notificationAccountId) return;
    _opens.add((
      action: action,
      navigation: controller.navigationIntent,
      edits: controller.composerEditRevision,
    ));
    if (_opens.length > 32) _opens.removeRange(0, _opens.length - 32);
    _routeOpens();
  }

  void _routeOpens() {
    if (_opens.isEmpty || _disposed || controller.preparingShutdown) return;
    final pending = _opens.last;
    if (pending.navigation != controller.navigationIntent ||
        pending.edits != controller.composerEditRevision) {
      _opens.clear();
      return;
    }
    final action = pending.action;
    if (action['room'] == verificationTarget) {
      _opens.clear();
      onVerificationRequests?.call();
      return;
    }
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
          : controller.showNotificationMessage(room, event),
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
    _startupRetry?.cancel();
    _cancelPending();
    _clearTimer?.cancel();
    _badgeTimer?.cancel();
    controller.rooms.removeListener(_roomsChanged);
    for (final signal in [..._viewSignals(controller), ..._sidebarSignals]) {
      signal.removeListener(_viewChanged);
    }
    controller.threadPanel.removeListener(_paneChanged);
    if (_pane case final pane?) {
      for (final signal in _viewSignals(pane)) {
        signal.removeListener(_viewChanged);
      }
    }
    _pane = null;
    controller.conversationObscured.removeListener(_viewChanged);
    controller.reads.removeListener(_readsChanged);
    controller.verificationOffers.removeListener(_offersChanged);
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
