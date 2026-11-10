// Flutter 3.47's windowing API is experimental. Keep the SDK-specific imports
// and feature activation here so the rest of Bloat uses an app-owned contract.
// ignore_for_file: implementation_imports, invalid_use_of_internal_member
import 'dart:async';
import 'dart:io';

import 'package:desktop_services/desktop_services.dart' as os;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter/src/foundation/_features.dart' as features;
import 'package:flutter/src/widgets/_window.dart';
import 'package:flutter/src/widgets/_window_macos.dart';

import '../app/app_windows.dart';

const _channel = MethodChannel('dev.slopbot.bloat/windows');

/// Native startup explicitly opts in; older/fixture hosts retain runApp's
/// implicit view. This changes no installed Flutter SDK or global feature flag.
Future<AppWindows?> openAppWindows() async {
  if (!Platform.isMacOS) return null;
  try {
    if (await _channel.invokeMethod<bool>('enabled') != true) return null;
  } on MissingPluginException {
    return null;
  }
  features.isWindowingEnabled = true;
  WidgetsBinding.instance.windowingOwner = createDefaultWindowingOwner();
  final windows = _MacosAppWindows();
  try {
    await windows.initialize();
    return windows;
  } catch (_) {
    windows.dispose();
    rethrow;
  }
}

class _CloseDelegate with RegularWindowControllerDelegate {
  _CloseDelegate(this.close);
  final Future<void> Function() close;
  bool _destroyed = false;

  @override
  void onWindowCloseRequested(RegularWindowController controller) {
    // Flutter 3.47 enters this callback directly from AppKit via FFI, without
    // draining Dart microtasks. Wake the isolate with an event: Future.then or
    // scheduleMicrotask alone can leave an idle window waiting to close.
    Timer.run(() {
      if (_destroyed) return;
      unawaited(
        Future<void>.sync(close).catchError((Object error, StackTrace stack) {
          FlutterError.reportError(
            FlutterErrorDetails(
              exception: error,
              stack: stack,
              library: 'Bloat desktop windows',
              context: ErrorDescription('while closing a window'),
            ),
          );
        }),
      );
    });
  }

  @override
  void onWindowDestroyed() => _destroyed = true;
}

class _MacosAppWindows extends AppWindows {
  RegularWindowController? _main, _settings;
  final _live = <RegularWindowController>{};
  Future<void> _operations = Future.value();
  bool _disposed = false;
  bool _dark = true;
  int _backgroundArgb = 0xff1e2024;

  // Flutter 3.47's generic factory drops constraints and registers controllers
  // twice, retaining a closed controller. Its macOS constructor does both once.
  // Keep this workaround beside the experimental imports for SDK upgrades.
  RegularWindowController _create({
    required String title,
    required Size size,
    required BoxConstraints constraints,
    required Future<void> Function() close,
  }) => RegularWindowControllerMacOS(
    owner: WidgetsBinding.instance.windowingOwner as WindowingOwnerMacOS,
    delegate: _CloseDelegate(close),
    title: title,
    size: size,
    constraints: constraints,
  );

  @override
  bool get settingsOpen => _settings != null;
  @override
  int? get settingsViewId => _settings?.rootView.viewId;

  Future<void> initialize() async {
    final main = _main = _create(
      title: 'Bloat',
      size: const Size(1180, 780),
      constraints: const BoxConstraints(minWidth: 760, minHeight: 560),
      close: hideMain,
    );
    _live.add(main);
    await _bind(main, primary: true);
  }

  Future<void> _bind(
    RegularWindowController controller, {
    required bool primary,
  }) => _channel.invokeMethod<void>('bind', {
    'viewId': controller.rootView.viewId,
    'windowHandle': (controller as WindowControllerMacOS).windowHandle.address,
    'primary': primary,
  });

  Future<void> _appearance(RegularWindowController controller) =>
      os.DesktopServices(viewId: controller.rootView.viewId).window
          .setAppearance(dark: _dark, backgroundArgb: _backgroundArgb);

  Future<void> _show(RegularWindowController controller) => _channel
      .invokeMethod<void>('show', {'viewId': controller.rootView.viewId});

  @override
  Future<void> showMain() async {
    if (_disposed || _main == null) return;
    await _show(_main!);
  }

  @override
  Future<void> hideMain() async {
    if (_disposed || _main == null) return;
    await _channel.invokeMethod<void>('hide', {
      'viewId': _main!.rootView.viewId,
    });
  }

  @override
  Future<void> showSettings() {
    return _enqueue(_openSettings);
  }

  // Serialize close/reopen requests without allowing a failed operation to
  // poison later requests. All windows still belong to this single engine.
  Future<void> _enqueue(Future<void> Function() operation) {
    final next = _operations.then((_) async {
      if (!_disposed) await operation();
    });
    _operations = next.catchError((Object _) {});
    return next;
  }

  Future<void> _openSettings() async {
    if (_disposed) return;
    if (_settings case final existing?) {
      await _show(existing);
      return;
    }
    final settings = _create(
      title: 'Bloat Settings',
      size: const Size(620, 740),
      constraints: const BoxConstraints(minWidth: 480, minHeight: 420),
      close: () async => onCloseSettings?.call(),
    );
    _live.add(settings);
    var bound = false;
    try {
      await _bind(settings, primary: false);
      bound = true;
      if (_disposed) return;
      await _appearance(settings);
      if (_disposed) return;
      _settings = settings;
      notifyListeners();
      // Mount and lay out this view before exposing its native window. The
      // engine-wide first-frame future already completed for the main window.
      final mounted = WidgetsBinding.instance.endOfFrame;
      WidgetsBinding.instance.scheduleForcedFrame();
      await mounted;
      if (_disposed || !identical(_settings, settings)) return;
      await _show(settings);
    } catch (_) {
      if (identical(_settings, settings)) {
        _settings = null;
        if (!_disposed) {
          notifyListeners();
          final unmounted = WidgetsBinding.instance.endOfFrame;
          WidgetsBinding.instance.scheduleForcedFrame();
          await unmounted;
        }
      }
      rethrow;
    } finally {
      if (!identical(_settings, settings)) {
        await _release(settings, bound: bound);
      }
    }
  }

  @override
  Future<void> closeSettings() => _enqueue(_closeSettings);

  Future<void> _closeSettings() async {
    final settings = _settings;
    if (_disposed || settings == null) return;
    // The app has already approved this close. Remove its native presentation
    // before waiting for Flutter to unmount routes or release native controls.
    await _channel.invokeMethod<void>('hide', {
      'viewId': settings.rootView.viewId,
    });
    if (_disposed) return;
    _settings = null;
    notifyListeners();
    // Unmount the view/navigator before the engine destroys the native view.
    // With main already hidden there may be no visible window to drive a frame.
    final unmounted = WidgetsBinding.instance.endOfFrame;
    WidgetsBinding.instance.scheduleForcedFrame();
    await unmounted;
    await _release(settings);
  }

  Future<void> _release(
    RegularWindowController controller, {
    bool bound = true,
  }) async {
    if (!_live.contains(controller)) return;
    try {
      if (bound) {
        await _channel.invokeMethod<void>('unbind', {
          'viewId': controller.rootView.viewId,
        });
      }
    } catch (error, stack) {
      FlutterError.reportError(
        FlutterErrorDetails(
          exception: error,
          stack: stack,
          library: 'Bloat desktop windows',
          context: ErrorDescription('while detaching a native window'),
        ),
      );
    } finally {
      _destroy(controller);
    }
  }

  void _destroy(RegularWindowController controller) {
    // Disposal can overlap a pending native bind/unbind reply.
    if (!_live.remove(controller)) return;
    controller.destroy();
    controller.dispose();
  }

  @override
  Future<void> setAppearance({
    required bool dark,
    required int backgroundArgb,
  }) async {
    _dark = dark;
    _backgroundArgb = backgroundArgb;
    if (_disposed) return;
    for (final controller in _live.toList()) {
      if (!_live.contains(controller)) continue;
      await _appearance(controller);
    }
  }

  @override
  Widget buildWindows({required Widget main, required Widget settings}) =>
      ViewCollection(
        views: [
          if (_main case final controller?)
            RegularWindow(
              key: const ValueKey('main-window'),
              controller: controller,
              child: main,
            ),
          if (_settings case final controller?)
            RegularWindow(
              key: ValueKey(controller.rootView.viewId),
              controller: controller,
              child: settings,
            ),
        ],
      );

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    onCloseSettings = null;
    for (final controller in _live.toList()) {
      unawaited(
        _channel
            .invokeMethod<void>('unbind', {
              'viewId': controller.rootView.viewId,
            })
            .catchError((Object _) {}),
      );
      _destroy(controller);
    }
    _settings = _main = null;
    super.dispose();
  }
}
