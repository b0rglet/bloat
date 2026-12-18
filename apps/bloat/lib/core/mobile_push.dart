import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../platform/account_registry.dart';
import 'read_state.dart';

abstract interface class MobilePushBackend {
  /// Registers [key] with [gateway], or removes the pusher when it is null.
  Future<void> configurePush(
    String appId,
    String key,
    String? gateway, {
    String deviceName = 'Bloat',
    Map<String, Object?> payload = const {},
  });

  /// Of [events], at most 100, those that the room's synced timeline places
  /// at or before [readThrough], leaving out thread replies.
  Future<List<String>> mainEventsReadThrough(
    String room,
    String readThrough,
    List<String> events,
  );
}

typedef MobilePushTarget = ({String account, String room, String event});

/// How this build receives background notifications.
enum MobilePushTransport {
  /// Apple's push service, through the build's Matrix push gateway.
  apns,

  /// Firebase Cloud Messaging, through the build's Matrix push gateway.
  fcm,

  /// UnifiedPush: the distributor's server is also the Matrix push gateway.
  unifiedPush;

  /// The transport of this build: iOS uses Apple's service and an Android
  /// build names its transport through its flavour. Null when there is none.
  static MobilePushTransport? get current {
    if (kIsWeb) return null;
    return switch (defaultTargetPlatform) {
      TargetPlatform.iOS => apns,
      TargetPlatform.android => switch (appFlavor) {
        'fcm' => fcm,
        'unifiedpush' => unifiedPush,
        _ => null,
      },
      _ => null,
    };
  }
}

class MobilePushService {
  MobilePushService({
    this.transport = MobilePushTransport.apns,
    String? gateway,
    String? appId,
  }) : gateway = gateway ?? _buildGateway(transport),
       appId = appId ?? _buildAppId(transport);
  final MobilePushTransport transport;

  /// The build's Matrix push gateway. UnifiedPush has none: each
  /// distributor's server reports its own with the registration.
  final String gateway;
  final String appId;
  static const channel = MethodChannel('dev.slopbot.bloat/mobile_push');

  static String _buildGateway(MobilePushTransport transport) =>
      switch (transport) {
        MobilePushTransport.apns => const String.fromEnvironment(
          'BLOAT_IOS_PUSH_GATEWAY',
        ),
        MobilePushTransport.fcm => const String.fromEnvironment(
          'BLOAT_ANDROID_PUSH_GATEWAY',
        ),
        MobilePushTransport.unifiedPush => '',
      };

  static String _buildAppId(MobilePushTransport transport) =>
      switch (transport) {
        MobilePushTransport.apns => const String.fromEnvironment(
          'BLOAT_IOS_PUSH_APP_ID',
          defaultValue: 'dev.slopbot.bloat',
        ),
        MobilePushTransport.fcm => const String.fromEnvironment(
          'BLOAT_ANDROID_PUSH_APP_ID',
          defaultValue: 'dev.slopbot.bloat.android',
        ),
        MobilePushTransport.unifiedPush => 'dev.slopbot.bloat',
      };

  bool get _validAppId => appId.isNotEmpty && appId.length <= 64;

  bool get configured => switch (transport) {
    MobilePushTransport.unifiedPush => _validAppId,
    _ => _validAppId && secureGateway(gateway),
  };

  /// An HTTPS gateway without credentials, query or fragment. With
  /// [loopback], plain HTTP to the homeserver's own loopback interface is
  /// accepted too, as the native library does for local test setups.
  static bool secureGateway(String value, {bool loopback = false}) {
    final uri = Uri.tryParse(value);
    return uri != null &&
        (uri.scheme == 'https' ||
            loopback &&
                uri.scheme == 'http' &&
                const ['localhost', '127.0.0.1', '::1'].contains(uri.host)) &&
        uri.host.isNotEmpty &&
        uri.userInfo.isEmpty &&
        !uri.hasQuery &&
        !uri.hasFragment;
  }

  /// The gateway for a native registration [state]: the build's own, or for
  /// UnifiedPush the one its distributor's server reported, if valid.
  String? gatewayFor(Map<Object?, Object?> state) => switch (transport) {
    MobilePushTransport.unifiedPush => switch (state['gateway']) {
      final String value when secureGateway(value, loopback: true) => value,
      _ => null,
    },
    _ => gateway,
  };

  String get deviceName => transport == MobilePushTransport.apns
      ? 'Bloat for iOS'
      : 'Bloat for Android';

  /// The gateway's `default_payload`. Apple shows the alert from it; on
  /// Android the app posts the notification itself.
  Map<String, Object?> get payload => switch (transport) {
    MobilePushTransport.apns => const {
      'aps': {'alert': 'New message', 'sound': 'default'},
    },
    MobilePushTransport.fcm || MobilePushTransport.unifiedPush => const {},
  };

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

  /// [interactive] is true when the person asked, for example with a tap.
  /// Android may then show a chooser again that was dismissed before.
  Future<Map<Object?, Object?>> registration(
    bool request, {
    bool interactive = false,
  }) async =>
      await channel.invokeMapMethod<Object?, Object?>(
        'registration',
        transport == MobilePushTransport.apns
            ? request
            : {'request': request, 'interactive': interactive},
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

  /// Withdraws account [id]'s delivered alerts that were read: those whose
  /// event [viewed] accepts and, in a room that [readThrough] reports read
  /// through its latest event, those that [readMain] places at or before
  /// that event outside threads. [readMain] gets all of a room's other
  /// alerts and chooses which to look up. A push names only its event, so a thread
  /// reply or a message newer than the read point cannot be told apart
  /// without that lookup.
  Future<void> clearViewed(
    String id,
    bool Function(String, String) viewed, {
    String? Function(String room)? readThrough,
    Future<Iterable<String>> Function(
      String room,
      String through,
      List<String> events,
    )?
    readMain,
  }) async {
    final alerts =
        await channel.invokeListMethod<Object?>('delivered', id) ?? const [];
    final identifiers = <String>[];
    // Room -> event -> its alerts.
    final remaining = <String, Map<String, List<String>>>{};
    for (final alert in alerts) {
      if (alert case {
        'id': final String identifier,
        'room': final String room,
        'event': final String event,
      }) {
        if (viewed(room, event)) {
          identifiers.add(identifier);
        } else {
          ((remaining[room] ??= {})[event] ??= []).add(identifier);
        }
      }
    }
    // Viewed alerts go first; a lookup can load history over the network.
    Future<void> withdraw(List<String> identifiers) async {
      if (identifiers.isEmpty) return;
      await channel.invokeMethod<void>('clearDelivered', {
        'account': id,
        'ids': identifiers,
      });
    }

    await withdraw(identifiers);
    if (readThrough == null || readMain == null) return;
    final read = <String>[];
    for (final MapEntry(key: room, value: events) in remaining.entries) {
      final through = readThrough(room);
      if (through == null) continue;
      final found = await readMain(room, through, events.keys.toList());
      read.addAll(found.expand((event) => events[event] ?? const []));
    }
    await withdraw(read);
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
    this.rooms,
  }) {
    reads?.addListener(_readsChanged);
    rooms?.addListener(_readsChanged);
  }
  final ReadTracker? reads;

  /// Changes when a room is read on another device, which does not change
  /// [reads] for a room that is not open here.
  final Listenable? rooms;
  Timer? _readTimer;
  bool _withdrawing = false, _readChangedDuringClear = false;

  /// Cache completed lookups while the read point is unchanged. Defer failed
  /// batches until refresh (including resume) so room updates do not keep
  /// paging history while offline.
  final _checked =
      <String, ({String through, Set<String> events, Set<String> deferred})>{};

  Future<Iterable<String>> _readMain(
    String room,
    String through,
    List<String> events,
  ) async {
    final prior = _checked[room];
    final checked = prior != null && prior.through == through
        ? prior
        : (_checked[room] = (through: through, events: {}, deferred: {}));
    // The core takes at most 100 events per call; the rest wait for the next
    // pass instead of being skipped.
    final unchecked = events
        .where(
          (event) =>
              !checked.events.contains(event) &&
              !checked.deferred.contains(event),
        )
        .take(100)
        .toList();
    if (unchecked.isEmpty) return const [];
    // Resume can arrive while this lookup is pending. Mark the batch now
    // so its failure won't suppress a refresh that has already been queued.
    checked.deferred.addAll(unchecked);
    try {
      final read = await backend.mainEventsReadThrough(room, through, unchecked);
      checked.deferred.removeAll(unchecked);
      checked.events.addAll(unchecked);
      // Read events should disappear from the next delivered list. If the
      // native removal failed, let that list trigger another attempt.
      checked.events.removeAll(read);
      return read;
    } catch (_) {
      return const [];
    }
  }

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
        final reads = this.reads!;
        _checked.removeWhere(
          (room, checked) => reads.readThroughLatest(room) != checked.through,
        );
        await service.clearViewed(
          id,
          reads.locallyViewed,
          readThrough: reads.readThroughLatest,
          readMain: _readMain,
        );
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

  /// With [request] the platform may ask the person, for example for
  /// permission. [interactive] says the person asked, as with a tap.
  Future<void> refresh({
    bool request = false,
    bool? enable,
    bool interactive = false,
  }) {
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
        for (final checked in _checked.values) {
          checked.deferred.clear();
        }
        _readsChanged();
        final state = enabled && configured
            ? await service.registration(request, interactive: interactive)
            : const {};
        if (_closed || _loggingOut) return;
        denied = state['permission'] == 'denied';
        final token = state['token'] as String?;
        final gateway = service.gatewayFor(state);
        final desired = token == null || gateway == null
            ? null
            : (appId: service.appId, key: token);
        // Temporary push-service unavailability must not delete a working pusher.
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
            gateway,
            deviceName: service.deviceName,
            payload: service.payload,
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
        status = _status(
          configured: configured,
          state: state,
          registered: desired != null,
          gateway: gateway,
        );
      } catch (_) {
        _confirmed = null;
        status = 'Could not update background notifications. Tap to retry.';
        _scheduleRetry();
      }
      if (!_closed) notifyListeners();
    });
    return _tail;
  }

  String _status({
    required bool configured,
    required Map<Object?, Object?> state,
    required bool registered,
    required String? gateway,
  }) {
    final (service: provider, settings: settings) = switch (service.transport) {
      MobilePushTransport.apns => (service: 'Apple', settings: 'iOS Settings'),
      MobilePushTransport.fcm => (
        service: 'Firebase',
        settings: 'Android settings',
      ),
      MobilePushTransport.unifiedPush => (
        service: 'UnifiedPush',
        settings: 'Android settings',
      ),
    };
    if (!configured) return 'This build has no push gateway configured.';
    if (!enabled) return 'Off for this account.';
    if (denied) return 'Notifications are disabled in $settings.';
    if (registered) return 'On for this account.';
    switch (state['unavailable']) {
      case 'firebase':
        return 'This build has no Firebase project configured.';
      case 'playServices':
        return 'Google Play services are unavailable on this device.';
      case 'distributor':
        return 'Install a UnifiedPush distributor, such as ntfy, then tap to '
            'retry.';
      case 'distributorChoice':
        return 'Tap to choose a UnifiedPush distributor.';
      case 'endpoint':
        return 'Your UnifiedPush distributor gave an address too long for '
            'Matrix. Tap to retry.';
    }
    if (state['noGateway'] == true ||
        state['gateway'] != null && gateway == null) {
      // Bloat never falls back to a public gateway that would learn which
      // rooms get notifications.
      return 'Your UnifiedPush server does not relay Matrix notifications.';
    }
    return state['failed'] == true
        ? '$provider registration failed. Tap to retry.'
        : 'Waiting for $provider notification registration.';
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
    rooms?.removeListener(_readsChanged);
    _readTimer?.cancel();
    _retry?.cancel();
    super.dispose();
  }
}
