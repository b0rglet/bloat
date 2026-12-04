/// Typed services backed by the registered native platform channels.
library;

import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'models.dart';
import 'time_zones.dart';

const _channel = MethodChannel('dev.slopbot.desktop_services/methods');
const _eventChannel = EventChannel('dev.slopbot.desktop_services/events');

class _NotificationRevision {
  _NotificationRevision([this.value]);
  int? value;
}

var _configuration = _NotificationRevision(0);
final _scopeConfigurations = <String, _NotificationRevision>{};
bool get _supported =>
    !kIsWeb &&
    (defaultTargetPlatform == TargetPlatform.macOS ||
        defaultTargetPlatform == TargetPlatform.windows ||
        defaultTargetPlatform == TargetPlatform.linux);
final _events = _eventChannel.receiveBroadcastStream().expand<DesktopEvent>((
  raw,
) {
  final event = raw as Map;
  return switch (event['type']) {
    'focus' => [
      DesktopFocusChanged(
        event['focused'] as bool,
        viewId: event['viewId'] as int?,
      ),
    ],
    'actionsAvailable' => [
      NotificationActionsAvailable(newAction: event['newAction'] != false),
    ],
    'displayPreferences' => [
      DesktopDisplayPreferencesChanged(DisplayPreferences.decode(event)),
    ],
    'files' => [
      DesktopFilesDropped(
        _decodeFiles(event['files'] as List),
        context: DesktopDropContext.decode(event['context'] as Map),
      ),
    ],
    'dropError' => [
      DesktopDropFailed(
        event['message'] as String,
        context: DesktopDropContext.decode(event['context'] as Map),
      ),
    ],
    _ => const [],
  };
});

void _requireSupported() {
  if (!_supported) {
    throw const DesktopException(
      DesktopErrorCode.unsupported,
      'Desktop service is unsupported on this platform.',
    );
  }
}

Future<T?> _invoke<T>(String method, [Map<String, Object?>? args]) async {
  final mobileMethod =
      !kIsWeb &&
      switch (defaultTargetPlatform) {
        TargetPlatform.iOS => const {
          'capabilities',
          'display.preferences',
          'authentication.start',
          'authentication.cancel',
          'files.pick',
          'files.pickPhotos',
          'files.read',
          'files.closeRead',
        }.contains(method),
        TargetPlatform.android => const {
          'capabilities',
          'authentication.start',
          'authentication.cancel',
          'files.pick',
          'files.pickPhotos',
          'files.read',
          'files.closeRead',
          'storage.read',
          'storage.write',
          'storage.delete',
        }.contains(method),
        _ => false,
      };
  if (!mobileMethod) _requireSupported();
  try {
    return await _channel.invokeMethod<T>(method, args);
  } on MissingPluginException {
    throw const DesktopException(
      DesktopErrorCode.unsupported,
      'Desktop implementation is not registered.',
    );
  } on PlatformException catch (error) {
    throw DesktopException(
      DesktopErrorCode.values.where((c) => c.name == error.code).firstOrNull ??
          DesktopErrorCode.failed,
      error.message ?? 'The desktop operation failed.',
    );
  }
}

Future<T?> _invokeForView<T>(
  int? viewId,
  String method, [
  Map<String, Object?>? args,
]) {
  if (viewId == null) return _invoke<T>(method, args);
  if (viewId < 0) {
    throw const DesktopException(
      DesktopErrorCode.invalidInput,
      'Invalid desktop view identifier.',
    );
  }
  if (kIsWeb || defaultTargetPlatform != TargetPlatform.macOS) {
    throw const DesktopException(
      DesktopErrorCode.unsupported,
      'Explicit desktop windows are not supported on this platform.',
    );
  }
  return _invoke<T>(method, {...?args, 'viewId': viewId});
}

class DesktopServices {
  /// [viewId] selects a macOS window registered by the native host. Omit it for
  /// the primary window. Notifications and protected storage remain per engine.
  const DesktopServices({this.viewId});
  final int? viewId;
  DesktopNotifications get notifications => const DesktopNotifications._();
  DesktopWindow get window => DesktopWindow._(viewId);
  DesktopAuthentication get authentication => DesktopAuthentication._(viewId);
  DesktopFiles get files => DesktopFiles._(viewId);
  DesktopStorage get storage => const DesktopStorage._();
  DesktopDisplayPreferences get displayPreferences =>
      const DesktopDisplayPreferences._();
  DesktopSpelling get spelling => const DesktopSpelling._();
  DesktopTimeZones get timeZones => const DesktopTimeZones._();
  Stream<DesktopEvent> get events =>
      !_supported && (kIsWeb || defaultTargetPlatform != TargetPlatform.iOS)
      ? const Stream.empty()
      : _events.where(
          (event) =>
              event is DesktopDisplayPreferencesChanged ||
              (event is DesktopFocusChanged
                  ? event.viewId == viewId
                  : viewId == null),
        );
  Future<DesktopCapabilities> capabilities() async {
    if (!_supported &&
        (kIsWeb ||
            defaultTargetPlatform != TargetPlatform.iOS &&
                defaultTargetPlatform != TargetPlatform.android)) {
      return const DesktopCapabilities();
    }
    try {
      final value = (await _invokeForView<Map>(viewId, 'capabilities'))!;
      return DesktopCapabilities(
        notifications: value['notifications'] == true,
        window: value['window'] == true,
        authentication: value['authentication'] == true,
        files: value['files'] == true,
      );
    } on DesktopException catch (error) {
      if (error.code == DesktopErrorCode.unsupported) {
        return const DesktopCapabilities();
      }
      rethrow;
    }
  }

  /// Terminal for this engine. Cancel subscriptions before disposing.
  Future<void> dispose() async {
    if (viewId != null) {
      throw const DesktopException(
        DesktopErrorCode.invalidInput,
        'Only the primary desktop services may dispose the engine services.',
      );
    }
    await _invoke<void>('dispose');
    _configuration = _NotificationRevision(0);
    _scopeConfigurations.clear();
  }
}

/// Opaque OS-protected records. Account formats and retention belong to the app.
class DesktopStorage {
  const DesktopStorage._();

  /// macOS stores all opaque records within [scope] in one protected Keychain
  /// item. Native serialization keeps each record mutation atomic. Windows
  /// retains its existing application vault and accepts unscoped calls only.
  /// Linux keeps unscoped records in one Secret Service item per application,
  /// accessed off the GTK main thread, and imports the records left by
  /// flutter_secure_storage once. Android keeps unscoped records in app-private
  /// preferences, each encrypted with AES-GCM under a non-exportable Android
  /// Keystore key.
  Map<String, Object?> _arguments(String key, String? scope) {
    if (scope != null &&
        (kIsWeb || defaultTargetPlatform != TargetPlatform.macOS)) {
      throw const DesktopException(
        DesktopErrorCode.unsupported,
        'Scoped secure storage is only supported on macOS.',
      );
    }
    return {'key': key, 'scope': ?scope};
  }

  Future<String?> read(String key, {String? scope}) =>
      _invoke<String>('storage.read', _arguments(key, scope));
  Future<void> write(String key, String value, {String? scope}) =>
      _invoke<void>('storage.write', {
        ..._arguments(key, scope),
        'value': value,
      });
  Future<void> delete(String key, {String? scope}) =>
      _invoke<void>('storage.delete', _arguments(key, scope));
}

class DesktopNotifications {
  const DesktopNotifications._();
  Future<NotificationSettings> settings() async => NotificationSettings.decode(
    (await _invoke<Map>('notifications.settings'))!,
  );
  Future<NotificationSettings> requestAuthorization() async =>
      NotificationSettings.decode(
        (await _invoke<Map>('notifications.requestAuthorization'))!,
      );
  Future<void> openSettings() => _invoke<void>('notifications.openSettings');
  Future<void> configure(NotificationConfiguration value) async {
    // Native may invalidate its revision before an operation fails. Until its
    // reply succeeds, no notification may use the preceding configuration.
    final configuration = _configuration = _NotificationRevision();
    configuration.value = (await _invoke<int>('notifications.configure', {
      'enabled': value.enabled,
      'sound': value.sound,
      'badge': value.badge,
      'clearDelivered': value.clearDelivered,
    }))!;
  }

  /// Null explicitly unbinds the account/scope; cold-start actions are buffered before the first binding.
  Future<void> setScope(String? scope) async {
    await _invoke<void>('notifications.scope', {'scope': scope});
    _scopeConfigurations.clear();
  }

  /// Registered opaque owners. Unregistered actions cannot navigate the host.
  Future<void> setScopes(Set<String> scopes) async {
    await _invoke<void>('notifications.scopes', {'scopes': scopes.toList()});
    _scopeConfigurations.removeWhere((scope, _) => !scopes.contains(scope));
  }

  Future<void> configureScope(
    String scope,
    NotificationConfiguration value,
  ) async {
    final configuration = _scopeConfigurations[scope] = _NotificationRevision();
    configuration.value = (await _invoke<int>('notifications.configureScope', {
      'scope': scope,
      'enabled': value.enabled,
      'sound': value.sound,
      'badge': value.badge,
      'clearDelivered': value.clearDelivered,
    }))!;
  }

  /// Replace the opaque content targets suppressed while the window is focused.
  /// An empty set clears suppression without marking any content as read.
  Future<void> updateView({
    required Set<String> suppressedTargets,
    String? scope,
  }) => _invoke<void>('notifications.view', {
    'targets': suppressedTargets.toList(),
    'scope': ?scope,
  });

  /// True means accepted by the OS; it does not promise a visible banner or sound.
  Future<bool> post(DesktopNotification value) async {
    _requireSupported();
    // A failed/pending scope is distinct from an unconfigured scope: it must
    // not fall back to a potentially equal global revision. Older replies fill
    // only their replaced holders and cannot acknowledge a newer request.
    final configuration =
        (_scopeConfigurations[value.scope] ?? _configuration).value;
    if (_configuration.value == null || configuration == null) return false;
    return (await _invoke<bool>('notifications.post', {
      'identifier': value.identifier,
      'scope': value.scope,
      'target': value.target,
      'visibilityTarget': value.visibilityTarget ?? value.target,
      'marker': value.marker,
      'title': value.title,
      'body': value.body,
      'sound': value.sound,
      'configuration': configuration,
    }))!;
  }

  Future<void> markViewed(
    String target,
    Iterable<String> markers, {
    String? scope,
  }) async {
    final values = markers.toList(growable: false);
    // Windows accepts at most 1,000 markers per request. Submit every batch
    // before yielding so channel FIFO keeps an implicit scope consistent if a
    // caller subsequently rebinds it. Await all replies; failures let callers
    // retry the whole idempotent clear without acknowledging partial success.
    await Future.wait<void>([
      for (var offset = 0; offset < values.length; offset += 1000)
        _invoke<void>('notifications.markViewed', {
          'target': target,
          'markers': values.sublist(
            offset,
            (offset + 1000).clamp(0, values.length),
          ),
          'scope': ?scope,
        }),
    ]);
  }

  Future<void> clearTarget(String target, {String? scope}) => _invoke<void>(
    'notifications.clearTarget',
    {'target': target, 'scope': ?scope},
  );
  Future<void> clearScope(String scope) =>
      _invoke<void>('notifications.clearScope', {'scope': scope});
  Future<void> clearAll() => _invoke<void>('notifications.clearAll');
  Future<void> setBadge(int count) =>
      _invoke<void>('notifications.badge', {'count': count});
  Future<List<NotificationAction>> takeActions() async =>
      ((await _invoke<List>('notifications.takeActions'))!)
          .map((v) => NotificationAction.decode(v as Map))
          .toList(growable: false);
}

class DesktopWindow {
  const DesktopWindow._(this._viewId);
  final int? _viewId;
  Future<WindowState> state() async {
    final value = (await _invokeForView<Map>(_viewId, 'window.state'))!;
    return WindowState(
      focused: value['focused'] as bool,
      visible: value['visible'] as bool,
    );
  }

  /// Matches native window chrome to the host's chosen visual appearance.
  Future<void> setAppearance({
    required bool dark,
    required int backgroundArgb,
  }) {
    if (backgroundArgb < 0 ||
        backgroundArgb > 0xffffffff ||
        backgroundArgb >> 24 != 0xff) {
      throw const DesktopException(
        DesktopErrorCode.invalidInput,
        'Window backgrounds must be opaque ARGB colors.',
      );
    }
    return _invokeForView<void>(_viewId, 'window.appearance', {
      'dark': dark,
      'backgroundArgb': backgroundArgb,
    });
  }

  /// macOS native material behind transparent regions of this window's scene.
  /// Other platforms explicitly reject it; callers should use their normal UI.
  Future<void> setGlass(bool enabled) async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.macOS) {
      throw const DesktopException(
        DesktopErrorCode.unsupported,
        'Native glass window materials are only available on macOS.',
      );
    }
    await _invokeForView<void>(_viewId, 'window.glass', {'enabled': enabled});
  }

  Future<void> show() => _invokeForView<void>(_viewId, 'window.show');
  Future<void> close() => _invokeForView<void>(_viewId, 'window.close');
}

class DesktopDisplayPreferences {
  const DesktopDisplayPreferences._();

  /// macOS and iOS report their native accessibility display preferences.
  Future<DisplayPreferences> read() async {
    if (kIsWeb ||
        (defaultTargetPlatform != TargetPlatform.macOS &&
            defaultTargetPlatform != TargetPlatform.iOS)) {
      throw const DesktopException(
        DesktopErrorCode.unsupported,
        'Native display preferences are available on macOS and iOS.',
      );
    }
    return DisplayPreferences.decode(
      (await _invoke<Map>('display.preferences'))!,
    );
  }
}

/// The macOS system spell checker, for text that Flutter draws itself. Ranges
/// are UTF-16 offsets into the checked text. It uses the user's spelling
/// languages and dictionary. Other platforms explicitly reject it.
class DesktopSpelling {
  const DesktopSpelling._();

  void _requireMacOS() {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.macOS) {
      throw const DesktopException(
        DesktopErrorCode.unsupported,
        'The system spell checker is only available on macOS.',
      );
    }
  }

  /// Misspelled words in [text], in order. Checking runs in the background.
  Future<List<TextRange>> check(String text) async {
    _requireMacOS();
    final reply = await _invoke<List>('spelling.check', {'text': text});
    final offsets = reply?.whereType<int>().toList();
    if (offsets == null ||
        offsets.length != reply!.length ||
        offsets.length.isOdd) {
      throw const DesktopException(
        DesktopErrorCode.failed,
        'The spell checker returned invalid ranges.',
      );
    }
    final ranges = <TextRange>[];
    for (var i = 0; i < offsets.length; i += 2) {
      final range = TextRange(start: offsets[i], end: offsets[i + 1]);
      if (range.start >= range.end ||
          range.end > text.length ||
          (ranges.isNotEmpty && range.start < ranges.last.end)) {
        throw const DesktopException(
          DesktopErrorCode.failed,
          'The spell checker returned invalid ranges.',
        );
      }
      ranges.add(range);
    }
    return ranges;
  }

  /// Corrections for the misspelled [word] of [text], best first. They take
  /// a moment each, so ask only for a word the user is correcting.
  Future<List<String>> guesses(String text, TextRange word) async {
    _requireMacOS();
    final reply = await _invoke<List>('spelling.guesses', {
      'text': text,
      'start': word.start,
      'end': word.end,
    });
    return [...?reply?.whereType<String>()];
  }

  /// Adds [word] to the user's dictionary, which every app shares.
  Future<void> learn(String word) async {
    _requireMacOS();
    await _invoke<void>('spelling.learn', {'word': word});
  }

  /// Stops reporting [word] until this engine's services are disposed.
  Future<void> ignore(String word) async {
    _requireMacOS();
    await _invoke<void>('spelling.ignore', {'word': word});
  }
}

final _linuxTimeZones = LinuxTimeZones();

/// The system's time-zone rules. Zones are IANA identifiers such as
/// `Europe/Berlin`. macOS asks Foundation; Linux reads the system's TZif
/// files. Other platforms reject these calls as `unsupported`.
class DesktopTimeZones {
  const DesktopTimeZones._();

  /// Whether this platform's implementation exists and has passed tests.
  bool get supported => !kIsWeb && (_macOS || _linux);

  static bool get _macOS => defaultTargetPlatform == TargetPlatform.macOS;
  static bool get _linux => defaultTargetPlatform == TargetPlatform.linux;

  /// Whether [name] has the form of a zone identifier. Use it before
  /// [offsetAt] for names from elsewhere, such as other people's profiles.
  static bool isZoneName(String name) => isTimeZoneName(name);

  void _require() {
    if (!supported) {
      throw const DesktopException(
        DesktopErrorCode.unsupported,
        'System time zones are available on macOS and Linux.',
      );
    }
  }

  /// The device's current zone, or null when the system does not name an
  /// IANA zone.
  Future<String?> current() async {
    _require();
    if (_linux) return _linuxTimeZones.current();
    final zone = await _invoke<String>('timeZones.current');
    if (zone != null && !isTimeZoneName(zone)) {
      throw const DesktopException(
        DesktopErrorCode.failed,
        'The system returned an invalid time zone.',
      );
    }
    return zone;
  }

  /// [zone]'s UTC offset at [instant], or null when the system does not know
  /// [zone]. Malformed names are rejected as `invalidInput`.
  Future<Duration?> offsetAt(String zone, DateTime instant) async {
    _require();
    if (!isTimeZoneName(zone)) {
      throw const DesktopException(
        DesktopErrorCode.invalidInput,
        'Invalid time zone name.',
      );
    }
    if (_linux) return (await _linuxTimeZones.zone(zone))?.offsetAt(instant);
    final seconds = await _invoke<int>('timeZones.offset', {
      'zone': zone,
      'millis': instant.millisecondsSinceEpoch,
    });
    if (seconds == null) return null;
    if (seconds.abs() >= 26 * 3600) {
      throw const DesktopException(
        DesktopErrorCode.failed,
        'The system returned an invalid time zone offset.',
      );
    }
    return Duration(seconds: seconds);
  }
}

class DesktopAuthentication {
  const DesktopAuthentication._(this._viewId);
  final int? _viewId;
  Future<Uri> authenticate({
    required Uri url,
    required Uri callback,
    bool ephemeral = false,
  }) async {
    if (!(url.scheme == 'https' ||
            url.scheme == 'http' &&
                const ['localhost', '127.0.0.1', '::1'].contains(url.host)) ||
        callback.scheme.isEmpty) {
      throw const DesktopException(
        DesktopErrorCode.invalidInput,
        'A secure URL and registered callback are required.',
      );
    }
    final result = Uri.parse(
      (await _invokeForView<String>(_viewId, 'authentication.start', {
        'url': url.toString(),
        'callback': callback.toString(),
        if (ephemeral) 'ephemeral': true,
      }))!,
    );
    if (result.scheme != callback.scheme ||
        result.host != callback.host ||
        result.path != callback.path) {
      throw const DesktopException(
        DesktopErrorCode.failed,
        'The browser returned an unexpected callback.',
      );
    }
    return result;
  }

  Future<void> cancel() =>
      _invokeForView<void>(_viewId, 'authentication.cancel');
}

List<DesktopFile> _decodeFiles(List values) => DesktopFile.decodeSelection(
  values,
  read: (id, offset, length) async => (await _invoke<Uint8List>('files.read', {
    'id': id,
    'offset': offset,
    'length': length,
  }))!,
  close: (id) => _invoke<void>('files.closeRead', {'id': id}),
);

class DesktopFiles {
  const DesktopFiles._(this._viewId);
  final int? _viewId;

  /// Null disables drops. Change the revision whenever their destination changes.
  Future<void> setDropContext(DesktopDropContext? value) {
    if (value != null && (value.context.isEmpty || value.epoch < 0)) {
      throw const DesktopException(
        DesktopErrorCode.invalidInput,
        'Invalid file drop context.',
      );
    }
    return _invokeForView<void>(_viewId, 'files.dropContext', {
      'context': value == null
          ? null
          : {'context': value.context, 'epoch': value.epoch},
    });
  }

  /// Cancellation throws DesktopException(cancelled); absent clipboard files return an empty list.
  Future<List<DesktopFile>> pick() async =>
      _decodeFiles((await _invokeForView<List>(_viewId, 'files.pick'))!);
  Future<List<DesktopFile>> pickPhotos() async =>
      _decodeFiles((await _invokeForView<List>(_viewId, 'files.pickPhotos'))!);

  /// On Linux, a URI selection can carry link text without a plain-text target.
  Future<List<DesktopFile>> paste({ValueChanged<String>? onText}) async {
    final includeText =
        onText != null && defaultTargetPlatform == TargetPlatform.linux;
    final value = await _invokeForView<Object>(
      _viewId,
      'files.paste',
      includeText ? {'includeText': true} : null,
    );
    if (includeText && value is String) {
      onText(value);
      return const [];
    }
    return _decodeFiles(value as List);
  }

  /// Copy the first frame at its original resolution. Clipboard pixels use
  /// straight RGBA on the wire, including for formats with transparency.
  Future<void> copyImage(Uint8List encoded) async {
    if (encoded.isEmpty || encoded.length > DesktopFile.maximumBytes) {
      throw const DesktopException(
        DesktopErrorCode.invalidInput,
        'Invalid image size.',
      );
    }
    final buffer = await ui.ImmutableBuffer.fromUint8List(encoded);
    ui.ImageDescriptor? descriptor;
    ui.Codec? codec;
    ui.Image? image;
    try {
      descriptor = await ui.ImageDescriptor.encoded(buffer);
      final width = descriptor.width, height = descriptor.height;
      if (width > 8192 || height > 8192 || width * height > 16777216) {
        throw const DesktopException(
          DesktopErrorCode.invalidInput,
          'Image too large to copy.',
        );
      }
      codec = await descriptor.instantiateCodec();
      image = (await codec.getNextFrame()).image;
      final data = await image.toByteData(
        format: ui.ImageByteFormat.rawStraightRgba,
      );
      if (data == null) {
        throw const DesktopException(
          DesktopErrorCode.failed,
          'Image pixels unavailable.',
        );
      }
      await _invokeForView<void>(_viewId, 'files.copyImage', {
        'width': width,
        'height': height,
        'rgba': data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
      });
    } finally {
      image?.dispose();
      codec?.dispose();
      descriptor?.dispose();
      buffer.dispose();
    }
  }

  /// Pick an explicit destination for a bounded, atomic file export.
  /// Null means the user cancelled. The destination is replaced only by commit.
  Future<DesktopFileSave?> beginSave(String name) async {
    if (name.isEmpty) {
      throw const DesktopException(
        DesktopErrorCode.invalidInput,
        'A filename is required.',
      );
    }
    final id = await _invokeForView<String>(_viewId, 'files.beginSave', {
      'name': name,
    });
    return id == null ? null : DesktopFileSave._(_viewId, id);
  }

  /// False means the user cancelled the save dialog.
  Future<bool> save(String name, Uint8List bytes) async {
    if (name.isEmpty ||
        bytes.isEmpty ||
        bytes.length > DesktopFile.maximumBytes) {
      throw const DesktopException(
        DesktopErrorCode.invalidInput,
        'Invalid or oversized file export.',
      );
    }
    return (await _invokeForView<bool>(_viewId, 'files.save', {
      'name': name,
      'bytes': bytes,
    }))!;
  }
}

/// An opaque, user-authorized destination. Always commit or cancel it.
/// Writes are serialized; at most [maximumChunkBytes] crosses the channel at once.
class DesktopFileSave {
  DesktopFileSave._(this._viewId, this._id);
  static const maximumChunkBytes = 256 * 1024;
  final int? _viewId;
  final String _id;
  Future<void> _pending = Future<void>.value();
  bool _finished = false;
  bool _failed = false;

  Future<void> _enqueue(String method, [Uint8List? bytes]) {
    final operation = _pending.then((_) async {
      if (_failed && method != 'files.cancelSave') {
        throw const DesktopException(
          DesktopErrorCode.failed,
          'The file export failed. Cancel it and start again.',
        );
      }
      try {
        await _invokeForView<void>(_viewId, method, {
          'id': _id,
          'bytes': ?bytes,
        });
      } catch (_) {
        _failed = true;
        rethrow;
      }
    });
    _pending = operation.catchError((Object _) {});
    return operation;
  }

  Future<void> write(Uint8List bytes) {
    if (_finished || bytes.isEmpty || bytes.length > maximumChunkBytes) {
      return Future.error(
        const DesktopException(
          DesktopErrorCode.invalidInput,
          'Invalid file export chunk or closed destination.',
        ),
      );
    }
    return _enqueue('files.writeSave', Uint8List.fromList(bytes));
  }

  Future<void> commit() {
    if (_finished) {
      return Future.error(
        const DesktopException(
          DesktopErrorCode.invalidInput,
          'The file export is already closed.',
        ),
      );
    }
    _finished = true;
    return _enqueue('files.commitSave');
  }

  Future<void> cancel() {
    _finished = true;
    return _enqueue('files.cancelSave');
  }
}
