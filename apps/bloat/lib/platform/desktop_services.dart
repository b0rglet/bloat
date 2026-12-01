import 'dart:convert';

import 'package:cryptography/dart.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:desktop_services/desktop_services.dart' as os;
import 'package:desktop_services/testing.dart' as os_test;

import 'mobile_platform.dart';

export 'package:desktop_services/desktop_services.dart'
    show
        DesktopDropContext,
        DesktopDropFailed,
        DesktopEvent,
        DesktopFile,
        DesktopFileSave,
        DesktopFilesDropped,
        DesktopFocusChanged,
        NotificationActionsAvailable;

String fileFailureMessage(Object error, String fallback) {
  final detail = switch (error) {
    os.DesktopException(:final message) => message,
    PlatformException(:final message) => message,
    _ => null,
  };
  return detail == null || detail.trim().isEmpty ? fallback : detail.trim();
}

class NotificationPreferences {
  const NotificationPreferences({
    this.enabled = true,
    this.previews = false,
    this.sound = true,
    this.badge = true,
    this.mentionsOnly = false,
  });
  final bool enabled, previews, sound, badge, mentionsOnly;
  factory NotificationPreferences.fromMap(Map<dynamic, dynamic> value) =>
      NotificationPreferences(
        enabled: (value['enabled'] ?? true) == true,
        previews: value['previews'] == true,
        sound: value['sound'] != false,
        badge: value['badge'] != false,
        mentionsOnly: value['mentionsOnly'] == true,
      );
  Map<String, bool> toMap() => {
    'enabled': enabled,
    'previews': previews,
    'sound': sound,
    'badge': badge,
    'mentionsOnly': mentionsOnly,
  };
  NotificationPreferences copyWith({
    bool? enabled,
    bool? previews,
    bool? sound,
    bool? badge,
    bool? mentionsOnly,
  }) => NotificationPreferences(
    enabled: enabled ?? this.enabled,
    previews: previews ?? this.previews,
    sound: sound ?? this.sound,
    badge: badge ?? this.badge,
    mentionsOnly: mentionsOnly ?? this.mentionsOnly,
  );
}

class DesktopStatus {
  const DesktopStatus({
    this.permission = 'unavailable',
    this.preferences = const NotificationPreferences(),
    this.focused = false,
    this.alerts = false,
    this.sound = false,
    this.badge = false,
  });
  final String permission;
  final NotificationPreferences preferences;
  final bool focused, alerts, sound, badge;
  bool get authorized =>
      permission == 'authorized' || permission == 'provisional';
  // Windows may have no per-app setting until it processes the first toast.
  // The native channel rechecks permission and Windows enforces delivery policy.
  bool get canAttemptDelivery =>
      authorized ||
      (defaultTargetPlatform == TargetPlatform.windows &&
          permission == 'unknown');
  factory DesktopStatus.fromMap(Map<dynamic, dynamic> value) => DesktopStatus(
    permission: value['permission'] as String? ?? 'unavailable',
    preferences: NotificationPreferences.fromMap(
      value['preferences'] as Map? ?? {},
    ),
    focused: value['focused'] == true,
    alerts: value['alerts'] == true,
    sound: value['sound'] == true,
    badge: value['badge'] == true,
  );
}

// Bloat policy/preferences and compatibility for injectable application tests.
// Only this adapter translates app account/room semantics to opaque OS scopes.
class DesktopServices {
  const DesktopServices();
  static const _channel = MethodChannel('dev.slopbot.bloat/desktop');
  static const _platform = os.DesktopServices();
  static NotificationPreferences? _configured;
  static os.NotificationConfiguration? _pendingConfiguration;
  static NotificationPreferences _notificationPreferences =
      const NotificationPreferences();
  static bool _notificationsSuspended = false;
  // Freedesktop notification actions belong to this live process. Withdraw
  // cards on quit because Linux cannot route them after Bloat exits.
  static bool get _withdrawOnSuspend =>
      _notificationsSuspended && defaultTargetPlatform == TargetPlatform.linux;
  static bool _bound = false;
  static bool _multipleAccounts = false;
  static Future<void> _preferenceTail = Future.value();
  static Future<T> _serial<T>(Future<T> Function() operation) {
    final result = _preferenceTail.then((_) => operation());
    _preferenceTail = result.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    return result;
  }

  Future<void> setWindowAppearance({
    required bool dark,
    required int backgroundArgb,
  }) async {
    if (!available) return;
    try {
      await _platform.window.setAppearance(
        dark: dark,
        backgroundArgb: backgroundArgb,
      );
    } on os.DesktopException {
      /* Unsupported window chrome never gates messaging. */
    } on MissingPluginException {
      /* Widget tests have no host window. */
    }
  }

  bool get available =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.macOS ||
          defaultTargetPlatform == TargetPlatform.windows ||
          defaultTargetPlatform == TargetPlatform.linux);

  /// File dialogs, attachment clipboard access and drops have native providers
  /// on macOS, Windows and Linux.
  bool get filesAvailable => available;
  bool get pickerAvailable => filesAvailable || mobilePlatform;

  void _requireFiles() {
    if (!filesAvailable) {
      throw PlatformException(
        code: 'unsupported',
        message: 'File services are unavailable on this platform.',
      );
    }
  }

  /// Native code captures this opaque destination before reading dropped files.
  Future<void> setAttachmentDropContext({
    required String? context,
    required int epoch,
  }) async {
    if (!filesAvailable) return;
    await _platform.files.setDropContext(
      context == null
          ? null
          : os.DesktopDropContext(context: context, epoch: epoch),
    );
  }

  Stream<os.DesktopEvent> get events =>
      available ? _platform.events : const Stream.empty();

  /// Read exposure needs window focus even when notifications are unavailable.
  Future<bool> windowFocused() async =>
      available && (await _platform.window.state()).focused;

  static Future<Map<String, dynamic>> _status({
    NotificationPreferences? saved,
  }) async {
    final value =
        saved ??
        NotificationPreferences.fromMap(
          (await _channel.invokeMethod<Map>('status'))?['preferences']
                  as Map? ??
              {},
        );
    if (_bound && !_multipleAccounts) {
      await _configure(value);
    } else if (_pendingConfiguration != null) {
      await _configureNative(_pendingConfiguration!);
    }
    final settings = await _platform.notifications.settings();
    final window = await _platform.window.state();
    return {
      'permission': settings.permission.name,
      'preferences': value.toMap(),
      'focused': window.focused,
      'alerts': settings.alerts,
      'sound': settings.sound,
      'badge': settings.badge,
    };
  }

  static Future<void> _configureNative(
    os.NotificationConfiguration value,
  ) async {
    final pending = os.NotificationConfiguration(
      enabled: value.enabled,
      sound: value.sound,
      badge: value.badge,
      clearDelivered:
          value.clearDelivered || _pendingConfiguration?.clearDelivered == true,
    );
    // Native admission changes before cleanup can fail. Keep both the retry
    // and any privacy cleanup outstanding until the full request succeeds.
    _pendingConfiguration = pending;
    await _platform.notifications.configure(pending);
    _pendingConfiguration = null;
  }

  static Future<void> _configure(NotificationPreferences value) async {
    final preferencesChanged = !mapEquals(
      _notificationPreferences.toMap(),
      value.toMap(),
    );
    // Clearing retained cards is account/privacy policy. Quit keeps cards for
    // macOS/Windows cold launch; Linux withdraws its live-client-only actions.
    final clearDelivered =
        !value.enabled ||
        _configured?.previews == true && !value.previews ||
        _withdrawOnSuspend;
    _notificationPreferences = value;
    if (_notificationsSuspended) {
      value = value.copyWith(enabled: false, sound: false, badge: false);
    }
    if (_pendingConfiguration != null ||
        _configured == null ||
        !mapEquals(_configured!.toMap(), value.toMap()) ||
        preferencesChanged && clearDelivered) {
      // Construct any concurrent post with the new privacy choice. Its old
      // native revision will be rejected until configuration is acknowledged.
      _configured = value;
      try {
        await _configureNative(
          os.NotificationConfiguration(
            enabled: value.enabled,
            sound: value.sound,
            badge: value.badge,
            clearDelivered: clearDelivered,
          ),
        );
      } catch (_) {
        _configured = null;
        rethrow;
      }
    }
  }

  Future<T?> invoke<T>(String method, [Map<String, dynamic>? args]) async {
    final mobileAuthentication =
        mobilePlatform &&
        (method == 'authenticate' || method == 'cancelAuthentication');
    if (!available && !mobileAuthentication) return null;
    try {
      final a = args ?? const <String, dynamic>{};
      Object? value;
      switch (method) {
        case 'suspendNotifications':
          await _serial(() async {
            _notificationsSuspended = a['suspended'] == true;
            // Native configuration invalidates posts already awaiting the OS.
            // This is runtime state; the user's preferences stay persisted.
            if (_multipleAccounts) {
              await _configureNative(
                os.NotificationConfiguration(
                  enabled: !_notificationsSuspended,
                  clearDelivered: _withdrawOnSuspend,
                ),
              );
            } else {
              await _configure(_notificationPreferences);
            }
          });
        case 'status':
          value = await _serial(() => _status());
        case 'preferences':
          value = await _serial(() async {
            final next = NotificationPreferences.fromMap(a);
            await _configure(next);
            await _channel.invokeMethod<void>('preferences', a);
            return _status(saved: next);
          });
        case 'requestNotifications':
          await _platform.notifications.requestAuthorization();
          value = await _serial(() => _status());
        case 'notificationSettings':
          await _platform.notifications.openSettings();
        case 'account':
          if (_multipleAccounts) _configured = null;
          _multipleAccounts = false;
          await _platform.notifications.setScope(a['id'] as String?);
          _bound = a['id'] != null;
        case 'accounts':
          await _serial(() async {
            if (!_multipleAccounts) {
              await _configureNative(
                os.NotificationConfiguration(enabled: !_notificationsSuspended),
              );
            }
            _multipleAccounts = true;
            final scopes = (a['ids'] as List).cast<String>().toSet();
            await _platform.notifications.setScopes(scopes);
            _bound = scopes.isNotEmpty;
          });
        case 'accountPreferences':
          final preferences = NotificationPreferences.fromMap(
            a['preferences'] as Map,
          );
          await _platform.notifications.configureScope(
            a['account'] as String,
            os.NotificationConfiguration(
              enabled: preferences.enabled,
              sound: preferences.sound,
              badge: preferences.badge,
              clearDelivered: a['clearDelivered'] == true,
            ),
          );
        case 'view':
          await _platform.notifications.updateView(
            suppressedTargets: (a['targets'] as List).cast<String>().toSet(),
            scope: a['account'] as String?,
          );
        case 'deliver':
          if (_notificationsSuspended) return false as T;
          final preferences = a['preferences'] is Map
              ? NotificationPreferences.fromMap(a['preferences'] as Map)
              : _configured ?? const NotificationPreferences();
          final replacementKey = const DartSha256().hashSync(
            utf8.encode(
              jsonEncode([a['account'], a['visibilityTarget'] ?? a['room']]),
            ),
          );
          value = await _platform.notifications.post(
            os.DesktopNotification(
              identifier: base64Url.encode(replacementKey.bytes),
              scope: a['account'] as String,
              target: a['room'] as String,
              visibilityTarget: a['visibilityTarget'] as String?,
              marker: a['event'] as String,
              title: preferences.previews ? a['title'] as String : 'Bloat',
              // A card without message content, such as a verification
              // request, names its kind instead.
              body: preferences.previews
                  ? a['body'] as String
                  : a['genericBody'] as String? ?? 'New message',
              sound: a['noisy'] == true,
            ),
          );
        case 'clearEvents':
          await _platform.notifications.markViewed(
            a['room'] as String,
            (a['events'] as List).cast<String>(),
            scope: a['account'] as String?,
          );
        case 'clearRoom':
          await _platform.notifications.clearTarget(
            a['room'] as String,
            scope: a['account'] as String?,
          );
        case 'clearAccount':
          await _platform.notifications.clearScope(a['account'] as String);
        case 'clearAll':
          await _platform.notifications.clearAll();
        case 'badge':
          if (_notificationsSuspended) return null;
          try {
            await _platform.notifications.setBadge(a['count'] as int);
          } on os.DesktopException catch (error) {
            // Some desktops implement notifications without application badges.
            // That optional decoration must not fail the notification refresh.
            if (error.code != os.DesktopErrorCode.unsupported) rethrow;
          }
        case 'takeOpens':
          value = (await _platform.notifications.takeActions())
              .map(
                (v) => {
                  'account': v.scope,
                  'room': v.target,
                  'event': v.marker,
                },
              )
              .toList();
        case 'showWindow':
          await _platform.window.show();
        case 'notificationTestCloseWindow':
          await _platform.window.close();
        case 'notificationTestState':
          final state = Map<String, dynamic>.from(
            await const os_test.DesktopTestProbe().state(
              a['account'] as String,
            ),
          );
          state['delivered'] = (state['delivered'] as List).map((raw) {
            final entry = Map<String, dynamic>.from(raw as Map);
            entry['room'] = entry.remove('target');
            entry['event'] = entry.remove('marker');
            return entry;
          }).toList();
          value = state;
        case 'saveAttachment':
          if (a['name'] is! String || a['bytes'] is! Uint8List) {
            throw const os.DesktopException(
              os.DesktopErrorCode.invalidInput,
              'Invalid attachment export.',
            );
          }
          value = await os.DesktopServices(viewId: a['viewId'] as int?).files
              .save(a['name'] as String, a['bytes'] as Uint8List);
        case 'authenticate':
          value = (await _platform.authentication.authenticate(
            url: Uri.parse(a['url'] as String),
            callback: Uri.parse('dev.slopbot.bloat:/auth/callback'),
            ephemeral: a['privateBrowser'] == true,
          )).toString();
        case 'cancelAuthentication':
          await _platform.authentication.cancel();
        case 'disposeNative':
          await _platform.dispose();
          _configured = null;
          _pendingConfiguration = null;
          _notificationsSuspended = false;
          _notificationPreferences = const NotificationPreferences();
          _bound = false;
          _multipleAccounts = false;
        default:
          throw PlatformException(
            code: 'unimplemented',
            message: 'Unknown Bloat desktop operation.',
          );
      }
      return value as T?;
    } on os.DesktopException catch (error) {
      throw PlatformException(
        code:
            method.contains('Attachment') &&
                error.code != os.DesktopErrorCode.unsupported
            ? 'attachment'
            : error.code.name,
        message: error.message,
      );
    } on MissingPluginException {
      throw PlatformException(
        code: 'unsupported',
        message: 'The Bloat desktop adapter is not registered.',
      );
    }
  }

  Future<DesktopStatus> status() async =>
      DesktopStatus.fromMap(await invoke<Map>('status') ?? {});
  Future<DesktopStatus> requestNotifications() async =>
      DesktopStatus.fromMap(await invoke<Map>('requestNotifications') ?? {});
  Future<DesktopStatus> savePreferences(NotificationPreferences value) async =>
      DesktopStatus.fromMap(
        await invoke<Map>('preferences', value.toMap()) ?? {},
      );
  Future<List<os.DesktopFile>> pickAttachments({
    bool paste = false,
    int? viewId,
    ValueChanged<String>? onPasteText,
  }) async {
    if (paste || !pickerAvailable) _requireFiles();
    try {
      final files = viewId == null
          ? _platform.files
          : os.DesktopServices(viewId: viewId).files;
      return await (paste ? files.paste(onText: onPasteText) : files.pick());
    } on os.DesktopException catch (error) {
      if (!paste && error.code == os.DesktopErrorCode.cancelled) {
        return const [];
      }
      throw PlatformException(
        code: error.code == os.DesktopErrorCode.unsupported
            ? 'unsupported'
            : 'attachment',
        message: error.message,
      );
    }
  }

  Future<List<os.DesktopFile>> pickPhotos() => _platform.files.pickPhotos();

  Future<os.DesktopFileSave?> beginFileSave(String name, {int? viewId}) {
    _requireFiles();
    return os.DesktopServices(viewId: viewId).files.beginSave(name);
  }

  Future<void> copyImage(Uint8List bytes) => _platform.files.copyImage(bytes);

  Future<bool> saveImage(String name, Uint8List bytes, {int? viewId}) =>
      saveAttachment(name, bytes, viewId: viewId);

  Future<bool> saveAttachment(
    String name,
    Uint8List bytes, {
    int? viewId,
  }) async {
    _requireFiles();
    return await invoke<bool>('saveAttachment', {
          'name': name,
          'bytes': bytes,
          'viewId': ?viewId,
        }) ??
        false;
  }

  Future<String> authenticate(String url, {bool privateBrowser = false}) async {
    final callback = await invoke<String>('authenticate', {
      'url': url,
      if (privateBrowser) 'privateBrowser': true,
    });
    if (callback == null) {
      throw PlatformException(
        code: 'unavailable',
        message: 'Browser sign-in is unavailable on this platform.',
      );
    }
    return callback;
  }
}
