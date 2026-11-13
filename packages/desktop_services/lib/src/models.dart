/// Values and events shared by desktop platform implementations.
library;

import 'dart:typed_data';

enum DesktopErrorCode {
  unsupported,
  denied,
  cancelled,
  notReady,
  invalidInput,
  failed,
}

class DesktopException implements Exception {
  const DesktopException(this.code, this.message);
  final DesktopErrorCode code;
  final String message;
  @override
  String toString() => 'DesktopException(${code.name}): $message';
}

enum NotificationPermission {
  unsupported,
  notDetermined,
  denied,
  authorized,
  provisional,
  unknown,
}

class NotificationSettings {
  const NotificationSettings({
    required this.permission,
    this.alerts = false,
    this.sound = false,
    this.badge = false,
  });
  final NotificationPermission permission;
  final bool alerts, sound, badge;
  bool get authorized =>
      permission == NotificationPermission.authorized ||
      permission == NotificationPermission.provisional;
  factory NotificationSettings.decode(Map value) => NotificationSettings(
    permission:
        NotificationPermission.values
            .where((p) => p.name == value['permission'])
            .firstOrNull ??
        NotificationPermission.unknown,
    alerts: value['alerts'] == true,
    sound: value['sound'] == true,
    badge: value['badge'] == true,
  );
}

class DesktopCapabilities {
  const DesktopCapabilities({
    this.notifications = false,
    this.window = false,
    this.authentication = false,
    this.files = false,
  });
  final bool notifications, window, authentication, files;
}

class WindowState {
  const WindowState({required this.focused, required this.visible});
  final bool focused, visible;
}

/// Effective native display preferences. Application appearance stays separate.
class DisplayPreferences {
  const DisplayPreferences({
    this.reduceTransparency = false,
    this.alwaysShowScrollbars = false,
  });
  final bool reduceTransparency, alwaysShowScrollbars;
  factory DisplayPreferences.decode(Map value) => DisplayPreferences(
    reduceTransparency: value['reduceTransparency'] == true,
    alwaysShowScrollbars: value['alwaysShowScrollbars'] == true,
  );
}

class NotificationConfiguration {
  const NotificationConfiguration({
    required this.enabled,
    this.sound = true,
    this.badge = true,
    this.clearDelivered = false,
  });

  /// Whether new deliveries are allowed. Disabling cancels pending requests;
  /// use [clearDelivered] to also remove already delivered notifications.
  final bool enabled;
  final bool sound, badge;

  /// Clear retained content and invalidate in-flight requests, e.g. on a privacy change.
  final bool clearDelivered;
}

class DesktopNotification {
  const DesktopNotification({
    required this.identifier,
    required this.scope,
    required this.target,
    required this.marker,
    required this.title,
    required this.body,
    this.sound = false,
    this.visibilityTarget,
  });
  final String identifier, scope, target, marker, title, body;
  final bool sound;

  /// Optional focus-suppression context. Routing and marker cleanup use
  /// [target]; replacement uses [identifier]. Defaults to [target] when absent.
  final String? visibilityTarget;
}

class NotificationAction {
  const NotificationAction({
    required this.scope,
    required this.target,
    required this.marker,
  });
  final String scope, target, marker;
  factory NotificationAction.decode(Map value) => NotificationAction(
    scope: value['scope'] as String,
    target: value['target'] as String,
    marker: value['marker'] as String,
  );
}

class DesktopFile {
  const DesktopFile({
    required this.name,
    required this.mime,
    required this.bytes,
  });
  final String name, mime;
  final Uint8List bytes;
  static const maximumBytes = 16 * 1024 * 1024, maximumCount = 4;
  factory DesktopFile.decode(Map value) {
    final bytes = value['bytes'];
    if (value['name'] is! String ||
        value['mime'] is! String ||
        bytes is! Uint8List ||
        bytes.isEmpty ||
        bytes.length > maximumBytes) {
      throw const DesktopException(
        DesktopErrorCode.invalidInput,
        'Invalid or oversized file payload.',
      );
    }
    return DesktopFile(
      name: value['name'] as String,
      mime: value['mime'] as String,
      bytes: bytes,
    );
  }
  static List<DesktopFile> decodeSelection(List values) {
    if (values.length > maximumCount) {
      throw const DesktopException(
        DesktopErrorCode.invalidInput,
        'Too many files.',
      );
    }
    return values
        .map((v) => DesktopFile.decode(v as Map))
        .toList(growable: false);
  }
}

sealed class DesktopEvent {
  const DesktopEvent();
}

class DesktopFocusChanged extends DesktopEvent {
  const DesktopFocusChanged(this.focused, {this.viewId});
  final bool focused;

  /// Null identifies the engine's default primary window.
  final int? viewId;
}

class DesktopDisplayPreferencesChanged extends DesktopEvent {
  const DesktopDisplayPreferencesChanged(this.preferences);
  final DisplayPreferences preferences;
}

class NotificationActionsAvailable extends DesktopEvent {
  const NotificationActionsAvailable({this.newAction = true});

  /// False when startup, rebinding or cancelled quit exposes an existing queue.
  /// Only a new OS action may supersede the host's newer navigation intent.
  final bool newAction;
}

/// Opaque caller-owned destination and revision captured when a drop is accepted.
class DesktopDropContext {
  const DesktopDropContext({required this.context, required this.epoch});
  final String context;
  final int epoch;

  factory DesktopDropContext.decode(Map value) {
    if (value['context'] is! String ||
        (value['context'] as String).isEmpty ||
        value['epoch'] is! int ||
        (value['epoch'] as int) < 0) {
      throw const DesktopException(
        DesktopErrorCode.invalidInput,
        'Invalid file drop context.',
      );
    }
    return DesktopDropContext(
      context: value['context'] as String,
      epoch: value['epoch'] as int,
    );
  }
}

class DesktopFilesDropped extends DesktopEvent {
  const DesktopFilesDropped(this.files, {required this.context});
  final List<DesktopFile> files;
  final DesktopDropContext context;
}

class DesktopDropFailed extends DesktopEvent {
  const DesktopDropFailed(this.message, {required this.context});
  final String message;
  final DesktopDropContext context;
}
