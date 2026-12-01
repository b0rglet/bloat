import 'dart:async';

import '../platform/desktop_services.dart';
import 'chat_controller.dart';
import 'models.dart';
import 'notification_coordinator.dart';

/// One owner for process-wide notification actions, visibility and badge output.
/// Account coordinators retain Matrix policy and independently coalesced messages.
class NotificationRouter {
  NotificationRouter({
    this.desktop = const DesktopServices(),
    required this.activateAccount,
    required this.savePreferences,
    this.openVerificationRequests,
  });

  final DesktopServices desktop;
  final Future<bool> Function(String id) activateAccount;

  /// Opens the settings of account [id] at its verification requests.
  final void Function(String id)? openVerificationRequests;
  final Future<void> Function(String id, NotificationPreferences value)
  savePreferences;
  final _accounts = <String, _AccountNotifications>{};
  Set<String> _registered = {};
  Set<String>? _published;
  StreamSubscription<DesktopEvent>? _events;
  Future<void>? _nativeTail;
  Future<void>? _permissionRequest;
  bool _attemptedPermission = false;
  bool _disposed = false, _paused = false, _focused = false;
  int _focusRevision = 0;
  bool _taking = false, _takeAgain = false, _routing = false;
  String? _active;
  int _navigation = 0;
  _PendingOpen? _pending;
  _OpenFence? _actionFence;
  Timer? _badgeTimer;

  NotificationCoordinator? forAccount(String id) => _accounts[id]?.coordinator;

  Future<void> _serial(Future<void> Function() action) {
    final result = _nativeTail == null
        ? Future<void>.sync(action)
        : _nativeTail!.then((_) => action());
    _nativeTail = result.catchError((Object _, StackTrace _) {});
    return result;
  }

  void _listen() {
    _events ??= desktop.events.listen((event) {
      if (_disposed) return;
      if (event is DesktopFocusChanged) {
        _focusRevision++;
        _focused = event.focused;
        for (final account in _accounts.values) {
          account.focusChanged();
        }
      } else if (event is NotificationActionsAvailable) {
        unawaited(_takeOpens(newAction: event.newAction).catchError(_report));
      }
    }, onError: _report);
  }

  void _report(Object error) {
    if (_disposed) return;
    for (final account in _accounts.values) {
      account.coordinator.notice.value =
          'Could not refresh desktop notifications.';
    }
  }

  // Authorization belongs to this installation. Several restored accounts may
  // become ready together, and an unanswered prompt must never block startup.
  void _considerPermission(_AccountNotifications account, String permission) {
    if (_attemptedPermission ||
        _paused ||
        !account.attached ||
        !account.ready ||
        !account.preferences.enabled ||
        permission != 'notDetermined') {
      return;
    }
    unawaited(
      _requestPermission().catchError((Object _) {
        if (account.attached && account.preferences.enabled) {
          account.coordinator.notice.value = 'Could not request desktop notification permission. Retry in Settings → Accounts.';
        }
      }),
    );
  }

  Future<void> _requestPermission() {
    _attemptedPermission = true;
    return _permissionRequest ??= _authorize().whenComplete(
      () => _permissionRequest = null,
    );
  }

  Future<void> _authorize() async {
    await desktop.requestNotifications();
    if (_disposed) return;
    final accounts = _accounts.values
        .where((account) => account.ready)
        .toList();
    await Future.wait([
      for (final account in accounts)
        account.coordinator.refresh().catchError(_report),
    ]);
  }

  Future<void> registerAccounts(Set<String> ids) async {
    if (_disposed) return;
    _actionFence ??= _fence();
    _registered = Set.of(ids);
    _listen();
    await _publishScopes();
    await _takeOpens();
  }

  Future<void> _publishScopes() => _serial(() async {
    if (_disposed) return;
    final scopes = {..._registered, ..._accounts.keys};
    if (_published != null &&
        scopes.length == _published!.length &&
        scopes.containsAll(_published!)) {
      return;
    }
    await desktop.invoke<void>('accounts', {'ids': scopes.toList()});
    _published = scopes;
    if (_pending != null && !scopes.contains(_pending!.action['account'])) {
      _pending = null;
    }
  });

  Future<NotificationCoordinator> attach(
    String id,
    ChatController controller, {
    required NotificationPreferences preferences,
  }) async {
    if (_disposed) throw StateError('Notification router has been disposed.');
    if (_accounts.containsKey(id)) {
      throw StateError('The account already owns notifications.');
    }
    _actionFence ??= _fence();
    final account = _AccountNotifications(this, id, controller, preferences);
    _accounts[id] = account;
    _listen();
    try {
      await _publishScopes();
      if (!account.attached) return account.coordinator;
      await account.configure(preferences, initial: true);
      if (!account.attached) return account.coordinator;
      await account.coordinator.start();
      if (!account.attached) return account.coordinator;
      account.ready = true;
      _considerPermission(account, account.coordinator.status.value.permission);
      if (_paused) await account.coordinator.pauseForQuit();
      await _takeOpens();
      await _routeOpen();
      return account.coordinator;
    } catch (_) {
      if (account.attached) _accounts.remove(id);
      await account.coordinator.dispose();
      await account.eventController.close();
      rethrow;
    }
  }

  void setActive(String? id, {bool userInitiated = true}) {
    if (_disposed) return;
    if (userInitiated) {
      _navigation++;
      _pending = null;
      for (final account in _accounts.values) {
        account.coordinator.cancelPendingOpens();
      }
    }
    if (_active == id) return;
    _active = id;
    for (final account in _accounts.values) {
      account.focusChanged();
      unawaited(account.publishView().catchError(_report));
    }
  }

  Future<void> remove(String id, {bool logout = false}) async {
    final account = _accounts.remove(id);
    if (logout) {
      _registered.remove(id);
      if (_pending?.action['account'] == id) _pending = null;
    }
    if (_active == id) _active = null;
    try {
      await Future.wait<void>([
        () async {
          // Revoke native admission immediately; a stream cancellation must
          // not leave a signed-out owner's already submitted card eligible.
          try {
            await _publishScopes();
          } finally {
            if (logout) {
              await desktop.invoke<void>('clearAccount', {'account': id});
            }
          }
        }(),
        if (account != null)
          () async {
            try {
              await account.coordinator.dispose();
            } finally {
              await account.eventController.close();
            }
          }(),
      ]);
    } finally {
      _queueBadge();
    }
  }

  ({int navigation, int edits}) _intent(ChatController controller) => (
    navigation: controller.navigationIntent,
    edits: controller.composerEditRevision,
  );

  _OpenFence _fence() => _OpenFence(_navigation, {
    for (final account in _accounts.values)
      account.controller: _intent(account.controller),
  });
  bool _current(_OpenFence fence) =>
      !_disposed &&
      fence.navigation == _navigation &&
      fence.intents.entries.every(
        (entry) => _intent(entry.key) == entry.value,
      ) &&
      // Cold actions can precede every restored controller. Automatic restored
      // selections and drafts keep these revisions zero; later navigation or
      // composer interaction wins even when its controller was not captured.
      _accounts.values.every(
        (account) =>
            _intent(account.controller) ==
            (fence.intents[account.controller] ?? (navigation: 0, edits: 0)),
      );

  Future<void> _takeOpens({bool newAction = false}) async {
    if (_disposed) return;
    // Capture intent when the OS reports a click, even while another drain or
    // scope publication is pending. Routine polls and readiness wakeups must
    // not give an older queued click a newer navigation/composer baseline.
    if (newAction || _actionFence == null) _actionFence = _fence();
    if (_published == null) return;
    _takeAgain = true;
    if (_taking) return;
    _taking = true;
    try {
      while (_takeAgain && !_disposed) {
        _takeAgain = false;
        final actions = await desktop.invoke<List>('takeOpens') ?? [];
        // A native click can enter the queue before this already-sent drain
        // executes. Its event owns any returned batch as well as the next
        // drain; readiness wakeups leave this fence unchanged.
        final fence = _actionFence!;
        if (!_current(fence)) continue;
        for (final action in actions.whereType<Map>()) {
          if (_registered.contains(action['account']) ||
              _accounts.containsKey(action['account'])) {
            // A newer OS click also supersedes opens already handed to an
            // account whose cached room list has not arrived yet.
            for (final account in _accounts.values) {
              account.coordinator.cancelPendingOpens();
            }
            _pending = _PendingOpen(Map<dynamic, dynamic>.of(action), fence);
          }
        }
      }
    } finally {
      _taking = false;
    }
    await _routeOpen();
  }

  Future<void> _routeOpen() async {
    if (_disposed || _paused || _routing) return;
    _routing = true;
    try {
      while (_pending != null) {
        final pending = _pending!;
        if (!_current(pending.fence)) {
          _pending = null;
          break;
        }
        final id = pending.action['account'] as String;
        final account = _accounts[id];
        // A cold action may arrive before the saved account finishes restoring.
        if (account == null || !account.ready) break;
        if (!await activateAccount(id)) break;
        if (!_current(pending.fence) || !account.attached || _paused) break;
        if (!identical(_pending, pending)) continue;
        _pending = null;
        setActive(id, userInitiated: false);
        account.coordinator.openNotification(pending.action);
      }
    } finally {
      _routing = false;
    }
  }

  void resumePendingOpens() {
    for (final account in _accounts.values) {
      account.coordinator.resumePendingOpens();
    }
    unawaited(_routeOpen().catchError(_report));
  }

  void _queueBadge() {
    if (_disposed || _paused) return;
    _badgeTimer ??= Timer(const Duration(milliseconds: 40), () {
      _badgeTimer = null;
      final count = _accounts.values.fold<int>(
        0,
        (sum, account) =>
            sum +
            (account.preferences.enabled && account.preferences.badge
                ? account.badge
                : 0),
      );
      unawaited(
        desktop
            .invoke<void>('badge', {'count': count.clamp(0, 2147483647)})
            .catchError(_report),
      );
    });
  }

  Future<void> refresh() async {
    for (final account in _accounts.values.toList()) {
      if (account.attached) await account.coordinator.refresh();
    }
  }

  Future<void> pauseForQuit() async {
    if (_disposed || _paused) return;
    _paused = true;
    _badgeTimer?.cancel();
    _badgeTimer = null;
    await Future.wait<void>([
      // Stop every local producer before waiting for the OS or an earlier
      // native settings request. Suspension must not leave delivery timers live.
      for (final account in _accounts.values)
        account.coordinator.pauseForQuit(),
      () async {
        try {
          await desktop.invoke<void>('suspendNotifications', {
            'suspended': true,
          });
        } catch (error) {
          _report(error);
        }
      }(),
    ]);
  }

  Future<void> resumeAfterQuit() async {
    if (_disposed || !_paused) return;
    try {
      await desktop.invoke<void>('suspendNotifications', {'suspended': false});
    } catch (error) {
      _report(error);
    }
    _paused = false;
    await Future.wait(
      _accounts.values.map((a) => a.coordinator.resumeAfterQuit()),
    );
    _queueBadge();
    resumePendingOpens();
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _pending = null;
    _badgeTimer?.cancel();
    await _events?.cancel();
    final accounts = _accounts.values.toList();
    _accounts.clear();
    for (final account in accounts) {
      await account.coordinator.dispose();
      await account.eventController.close();
    }
  }
}

class _OpenFence {
  const _OpenFence(this.navigation, this.intents);
  final int navigation;
  final Map<ChatController, ({int navigation, int edits})> intents;
}

class _PendingOpen {
  const _PendingOpen(this.action, this.fence);
  final Map<dynamic, dynamic> action;
  final _OpenFence fence;
}

class _NotificationConfigurationAttempt {
  _NotificationConfigurationAttempt({required this.clearDelivered});
  final bool clearDelivered;
  bool failed = false;
}

class _AccountNotifications extends DesktopServices {
  _AccountNotifications(
    this.router,
    this.id,
    this.controller,
    this.preferences,
  ) {
    coordinator = NotificationCoordinator(
      controller,
      desktop: this,
      onVerificationRequests: () => router.openVerificationRequests?.call(id),
      windowFocused: () => router._focused,
    );
  }
  final NotificationRouter router;
  final String id;
  final ChatController controller;
  NotificationPreferences preferences;
  _NotificationConfigurationAttempt? _configurationAttempt;
  late final NotificationCoordinator coordinator;
  final eventController = StreamController<DesktopEvent>.broadcast(sync: true);
  bool ready = false;
  int badge = 0;
  Set<String> targets = {};
  bool get attached =>
      identical(router._accounts[id], this) && !router._disposed;
  bool get active => router._active == id;
  @override
  Stream<DesktopEvent> get events => eventController.stream;

  void focusChanged() {
    if (attached) {
      eventController.add(DesktopFocusChanged(active && router._focused));
    }
  }

  Future<void> publishView() async {
    if (!attached) return;
    await router.desktop.invoke<void>('view', {
      'account': id,
      'targets': active ? targets.toList() : <String>[],
    });
  }

  Future<void> configure(
    NotificationPreferences next, {
    bool initial = false,
  }) async {
    if (!attached) return;
    final previous = preferences;
    final attempt = _NotificationConfigurationAttempt(
      clearDelivered:
          _configurationAttempt?.clearDelivered == true ||
          !next.enabled ||
          (!initial && previous.previews && !next.previews),
    );
    _configurationAttempt = attempt;
    // Construct concurrent posts with the new privacy choice before the native
    // revision acknowledgement can make that configuration usable by callers.
    preferences = next;
    coordinator.updateEffectivePreferences(next);
    try {
      await router.desktop.invoke<void>('accountPreferences', {
        'account': id,
        'preferences': next.toMap(),
        'clearDelivered': attempt.clearDelivered,
      });
    } catch (_) {
      attempt.failed = true;
      if (identical(_configurationAttempt, attempt)) {
        preferences = previous;
        if (attached) coordinator.updateEffectivePreferences(previous);
      }
      rethrow;
    }
    if (identical(_configurationAttempt, attempt)) {
      _configurationAttempt = null;
    }
    if (!attached) return;
    router._queueBadge();
  }

  @override
  Future<DesktopStatus> status() async {
    if (_configurationAttempt?.failed == true) await configure(preferences);
    final focusRevision = router._focusRevision;
    final value = await router.desktop.status();
    router._considerPermission(this, value.permission);
    if (focusRevision == router._focusRevision) router._focused = value.focused;
    return DesktopStatus(
      permission: value.permission,
      preferences: preferences,
      focused: active && router._focused,
      alerts: value.alerts,
      sound: value.sound,
      badge: value.badge,
    );
  }

  @override
  Future<DesktopStatus> savePreferences(NotificationPreferences value) async {
    if (!attached) return coordinator.status.value;
    await configure(value);
    if (!attached) return coordinator.status.value;
    try {
      await router.savePreferences(id, value);
    } catch (_) {
      throw const ChatFailure(
        'Notification settings apply for this session, but could not be saved. Try again.',
        retryable: true,
      );
    }
    if (!attached) return coordinator.status.value;
    return status();
  }

  @override
  Future<DesktopStatus> requestNotifications() async {
    if (!attached) return coordinator.status.value;
    await router._requestPermission();
    return attached ? status() : coordinator.status.value;
  }

  @override
  Future<T?> invoke<T>(String method, [Map<String, dynamic>? args]) async {
    if (!attached) return null;
    final values = args ?? const <String, dynamic>{};
    switch (method) {
      case 'account':
      case 'suspendNotifications':
        return null;
      case 'takeOpens':
        return <dynamic>[] as T;
      case 'view':
        targets = (values['targets'] as List).cast<String>().toSet();
        await publishView();
        return null;
      case 'badge':
        badge = values['count'] as int;
        router._queueBadge();
        return null;
      case 'deliver':
        final multiple =
            {...router._registered, ...router._accounts.keys}.length > 1;
        return router.desktop.invoke<T>(method, {
          ...values,
          'account': id,
          'preferences': preferences.toMap(),
          if (multiple && preferences.previews)
            'title': '${values['title']} — ${controller.backend.userId}',
        });
      case 'clearEvents':
      case 'clearRoom':
        return router.desktop.invoke<T>(method, {...values, 'account': id});
      default:
        return router.desktop.invoke<T>(method, args);
    }
  }
}
