import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../platform/account_registry.dart';
import 'read_state.dart';

abstract interface class MobilePushBackend {
  Future<void> configurePush(String appId, String key, String? gateway);
}

typedef MobilePushTarget = ({String account, String room, String event});

class MobilePushService {
  MobilePushService({
    this.gateway = const String.fromEnvironment('BLOAT_IOS_PUSH_GATEWAY'),
    this.appId = const String.fromEnvironment(
      'BLOAT_IOS_PUSH_APP_ID',
      defaultValue: 'dev.slopbot.bloat',
    ),
  });
  final String gateway, appId;
  static const channel = MethodChannel('dev.slopbot.bloat/mobile_push');
  bool get configured {
    final uri = Uri.tryParse(gateway);
    return uri != null &&
        uri.scheme == 'https' &&
        uri.host.isNotEmpty &&
        uri.userInfo.isEmpty &&
        !uri.hasQuery &&
        !uri.hasFragment &&
        appId.isNotEmpty &&
        appId.length <= 64;
  }

  Future<void> start(
    VoidCallback changed,
    ValueChanged<MobilePushTarget> open,
  ) async {
    Future<void> takeAction() async {
      final data = await channel.invokeMapMethod<String, String>('takeAction');
      if (data case {
        'account': final String account,
        'room': final String room,
        'event': final String event,
      }) {
        open((account: account, room: room, event: event));
      }
    }

    channel.setMethodCallHandler((call) async {
      if (call.method == 'action') await takeAction();
      if (call.method == 'registrationChanged') changed();
    });
    await takeAction();
  }

  Future<Map<Object?, Object?>> registration(bool request) async =>
      await channel.invokeMapMethod<Object?, Object?>(
        'registration',
        request,
      ) ??
      {};
  Future<void> settings() async {
    await channel.invokeMethod<bool>('settings');
  }

  Future<void> clear(String id) => channel.invokeMethod<void>('clear', id);

  /// Withdraws this device's push token once no saved account is left, so
  /// the gateway reports it unregistered and homeservers drop the pushers
  /// that a local-only removal could not withdraw.
  Future<void> unregister() => channel.invokeMethod<void>('unregister');

  Future<void> clearViewed(
    String id,
    bool Function(String, String) viewed,
  ) async {
    final alerts =
        await channel.invokeListMethod<Object?>('delivered', id) ?? const [];
    final identifiers = <String>[
      for (final alert in alerts)
        if (alert case {
          'id': final String identifier,
          'room': final String room,
          'event': final String event,
        })
          if (viewed(room, event)) identifier,
    ];
    if (identifiers.isNotEmpty) {
      await channel.invokeMethod<void>('clearDelivered', {
        'account': id,
        'ids': identifiers,
      });
    }
  }

  void dispose() => channel.setMethodCallHandler(null);
}

/// Serializes preference, Keychain and homeserver changes for one local login.
class MobilePushAccount extends ChangeNotifier {
  MobilePushAccount(
    this.id,
    this.backend,
    this.service, {
    this.registry = const AccountRegistry(),
    this.reads,
  }) {
    reads?.addListener(_readsChanged);
  }
  final ReadTracker? reads;
  Timer? _readTimer;
  bool _withdrawing = false, _readChangedDuringClear = false;

  void _readsChanged() {
    if (!service.configured ||
        !enabled ||
        _closed ||
        _loggingOut ||
        reads == null) {
      return;
    }
    if (_withdrawing) {
      _readChangedDuringClear = true;
      return;
    }
    _readTimer ??= Timer(const Duration(milliseconds: 250), () async {
      _readTimer = null;
      if (_closed || _loggingOut) return;
      _withdrawing = true;
      try {
        await service.clearViewed(id, reads!.locallyViewed);
      } on PlatformException {
        // Notification Center may be unavailable. Reconcile on the next read or resume.
      } finally {
        _withdrawing = false;
        if (_readChangedDuringClear) {
          _readChangedDuringClear = false;
          _readsChanged();
        }
      }
    });
  }

  final String id;
  final MobilePushBackend backend;
  final MobilePushService service;
  final AccountRegistry registry;
  String status = 'Checking notification settings…';
  bool enabled = true, denied = false, _closed = false;
  bool _loggingOut = false;
  Timer? _retry;
  var _retrySeconds = 15;

  void _scheduleRetry() {
    if (_closed || _loggingOut || _retry != null) return;
    _retry = Timer(Duration(seconds: _retrySeconds), () {
      _retry = null;
      unawaited(refresh(request: true));
    });
    _retrySeconds = (_retrySeconds * 2).clamp(15, 300);
  }

  Future<void> _tail = Future.value();
  ({String appId, String key})? _confirmed;

  Future<void> refresh({bool request = false, bool? enable}) {
    _tail = _tail.then((_) async {
      if (_closed || _loggingOut) return;
      try {
        var prefs = await registry.readNotificationPreferences(id);
        if (enable != null) {
          prefs = prefs.copyWith(enabled: enable);
          await registry.writeNotificationPreferences(id, prefs);
        }
        enabled = prefs.enabled;
        if (enable == false) await service.clear(id);
        await registry.retirePushers(id, (appId, key) async {
          // A prior sign-in can use this same APNs key. Deletion (including
          // a lost response) invalidates our last confirmed registration.
          if (_confirmed == (appId: appId, key: key)) _confirmed = null;
          await backend.configurePush(appId, key, null);
        });
        if (_closed || _loggingOut) return;
        final saved = await registry.readPushBinding(id);
        if (_closed || _loggingOut) return;
        final configured = service.configured;
        _readsChanged();
        final state = enabled && configured
            ? await service.registration(request)
            : const {};
        if (_closed || _loggingOut) return;
        denied = state['permission'] == 'denied';
        final token = state['token'] as String?;
        final desired = token == null
            ? null
            : (appId: service.appId, key: token);
        // Temporary APNs unavailability must not delete a working pusher.
        if (saved != null &&
            (!enabled ||
                denied ||
                !configured ||
                desired != null && saved != desired)) {
          await backend.configurePush(saved.appId, saved.key, null);
          await registry.writePushBinding(id, null);
          _confirmed = null;
        }
        if (_closed || _loggingOut) return;
        if (desired != null && desired != _confirmed) {
          // Journal the key before posting. A lost reply can still be removed on opt-out.
          await registry.writePushBinding(id, desired);
          if (_closed || _loggingOut) return;
          await backend.configurePush(
            desired.appId,
            desired.key,
            service.gateway,
          );
          _confirmed = desired;
        }
        if (state['failed'] == true) {
          _scheduleRetry();
        } else {
          _retry?.cancel();
          _retry = null;
          _retrySeconds = 15;
        }
        status = !configured
            ? 'This build has no push gateway configured.'
            : !enabled
            ? 'Off for this account.'
            : denied
            ? 'Notifications are disabled in iOS Settings.'
            : desired != null
            ? 'On for this account.'
            : state['failed'] == true
            ? 'Apple registration failed. Tap to retry.'
            : 'Waiting for Apple notification registration.';
      } catch (_) {
        _confirmed = null;
        status = 'Could not update background notifications. Tap to retry.';
        _scheduleRetry();
      }
      if (!_closed) notifyListeners();
    });
    return _tail;
  }

  Future<void> prepareLogout() async {
    _loggingOut = true;
    _retry?.cancel();
    _retry = null;
    await _tail;
    try {
      final saved = await registry.readPushBinding(id);
      if (saved != null) {
        await backend.configurePush(saved.appId, saved.key, null);
        await registry.writePushBinding(id, null);
      }
    } catch (_) {
      // Always allow server-side session revocation, including when the key expired.
    }
    _confirmed = null;
    try {
      await service.clear(id);
    } catch (_) {}
  }

  void resumeAfterFailedLogout() {
    if (!_loggingOut || _closed) return;
    _loggingOut = false;
    unawaited(refresh());
  }

  @override
  void dispose() {
    _closed = true;
    reads?.removeListener(_readsChanged);
    _readTimer?.cancel();
    _retry?.cancel();
    super.dispose();
  }
}
