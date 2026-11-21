// Flutter 3.47's windowing API is experimental. Keep the SDK-specific imports
// and feature activation here so the rest of Bloat uses an app-owned contract.
// ignore_for_file: implementation_imports, invalid_use_of_internal_member
import 'dart:async';
import 'dart:io';
import 'dart:ui' show FlutterView;

import 'package:desktop_services/desktop_services.dart' as os;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter/src/foundation/_features.dart' as features;
import 'package:flutter/src/widgets/_window.dart';
import 'package:flutter/src/widgets/_window_linux.dart';

import '../app/app_windows.dart';

const _channel = MethodChannel('dev.slopbot.bloat/windows');

/// The runner keeps its GTK main window, which owns quit, the instance lease
/// and notification focus, as the implicit view. Settings and About open in
/// their own windows. Older/fixture hosts without the window channel keep the
/// in-window presentation.
Future<AppWindows?> openLinuxAppWindows() async {
  if (!Platform.isLinux) return null;
  final main = WidgetsBinding.instance.platformDispatcher.implicitView;
  if (main == null) return null;
  try {
    if (await _channel.invokeMethod<bool>('enabled') != true) return null;
  } on MissingPluginException {
    return null;
  }
  features.isWindowingEnabled = true;
  WidgetsBinding.instance.windowingOwner = WindowingOwnerLinux();
  return _LinuxAppWindows(main);
}

class _CloseDelegate with RegularWindowControllerDelegate {
  _CloseDelegate(this.close);
  final Future<void> Function() close;
  bool _destroyed = false;

  @override
  void onWindowCloseRequested(RegularWindowController controller) {
    // GTK delivers this through FFI without draining Dart microtasks; wake the
    // isolate with an event before running the app's close policy.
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

enum _AuxiliaryWindow {
  settings('Bloat Settings', Size(620, 740)),
  about('About Bloat', Size(620, 700));

  const _AuxiliaryWindow(this.title, this.size);
  final String title;
  final Size size;
}

class _LinuxAppWindows extends AppWindows {
  _LinuxAppWindows(this._main) {
    // Flutter 3.47's Linux embedder sends no view focus events, so keyboard
    // focus would stay in a window the user left. Follow GTK activation.
    _mainFocus = const os.DesktopServices().events.listen((event) {
      if (event is os.DesktopFocusChanged &&
          event.viewId == null &&
          event.focused) {
        _focus(_mainScope);
      }
    }, onError: (Object _) {});
  }

  final FlutterView _main;
  final _mainScope = FocusScopeNode(debugLabel: 'Main window');
  final _scopes = {
    for (final kind in _AuxiliaryWindow.values)
      kind: FocusScopeNode(debugLabel: kind.title),
  };
  StreamSubscription<os.DesktopEvent>? _mainFocus;
  // Created on first use and kept: Flutter 3.47 aborts on X11 when a secondary
  // view is destroyed, so a closed window is hidden with its content unmounted.
  final _windows = <_AuxiliaryWindow, RegularWindowController>{};
  final _open = <_AuxiliaryWindow>{};
  Future<void> _operations = Future.value();
  bool _disposed = false;

  @override
  bool get settingsOpen => _open.contains(_AuxiliaryWindow.settings);
  @override
  int? get settingsViewId => settingsOpen
      ? _windows[_AuxiliaryWindow.settings]?.rootView.viewId
      : null;
  @override
  bool get aboutOpen => _open.contains(_AuxiliaryWindow.about);
  @override
  int? get aboutViewId =>
      aboutOpen ? _windows[_AuxiliaryWindow.about]?.rootView.viewId : null;

  @override
  Future<void> showMain() async {
    if (!_disposed) await const os.DesktopServices().window.show();
  }

  /// Closing the Linux main window quits Bloat; it is never hidden alone.
  @override
  Future<void> hideMain() async {}

  @override
  Future<void> showSettings() =>
      _enqueue(() => _openAuxiliary(_AuxiliaryWindow.settings));

  @override
  Future<void> showAbout() =>
      _enqueue(() => _openAuxiliary(_AuxiliaryWindow.about));

  @override
  Future<void> closeSettings() =>
      _enqueue(() => _closeAuxiliary(_AuxiliaryWindow.settings));

  @override
  Future<void> closeAbout() =>
      _enqueue(() => _closeAuxiliary(_AuxiliaryWindow.about));

  // Serialize close/reopen requests without allowing a failed operation to
  // poison later requests.
  Future<void> _enqueue(Future<void> Function() operation) {
    final next = _operations.then((_) async {
      if (!_disposed) await operation();
    });
    _operations = next.catchError((Object _) {});
    return next;
  }

  void _focus(FocusScopeNode scope) {
    if (!_disposed && scope.context != null && !scope.hasFocus) {
      scope.requestFocus();
    }
  }

  Map<String, Object> _handle(RegularWindowController controller) => {
    'windowHandle': (controller as WindowControllerLinux).windowHandle.address,
  };

  Future<void> _openAuxiliary(_AuxiliaryWindow kind) async {
    final existing = _windows[kind];
    if (existing != null) {
      // Remount the content; a hidden view draws nothing until it is shown,
      // so present the window rather than waiting for a frame.
      if (_open.add(kind)) notifyListeners();
      await _channel.invokeMethod<void>('present', _handle(existing));
      return;
    }
    final owner = WidgetsBinding.instance.windowingOwner as WindowingOwnerLinux;
    // GTK presents a new window on its first frame.
    final controller = owner.createRegularWindowController(
      title: kind.title,
      size: kind.size,
      constraints: const BoxConstraints(minWidth: 480, minHeight: 420),
      resizable: true,
      delegate: _CloseDelegate(
        () async => switch (kind) {
          _AuxiliaryWindow.settings => onCloseSettings?.call(),
          _AuxiliaryWindow.about => onCloseAbout?.call(),
        },
      ),
    );
    _windows[kind] = controller;
    controller.addListener(() {
      if (_open.contains(kind) && controller.isActivated) {
        _focus(_scopes[kind]!);
      }
    });
    await _channel.invokeMethod<void>('adopt', _handle(controller));
    if (_disposed) return;
    _open.add(kind);
    notifyListeners();
  }

  Future<void> _closeAuxiliary(_AuxiliaryWindow kind) async {
    final controller = _windows[kind];
    if (controller == null || !_open.remove(kind)) return;
    // The app has approved this close: hide it, then unmount its content.
    await _channel.invokeMethod<void>('hide', _handle(controller));
    notifyListeners();
  }

  /// GTK's dark preference is per process, so the main window's setting also
  /// styles Settings and About. Linux has no native glass material.
  @override
  Future<void> setAppearance({
    required bool dark,
    required int backgroundArgb,
    bool glass = false,
  }) => _enqueue(() async {
    try {
      await const os.DesktopServices().window.setAppearance(
        dark: dark,
        backgroundArgb: backgroundArgb,
      );
    } on os.DesktopException {
      /* Window chrome never gates the app. */
    }
  });

  @override
  Widget buildWindows({
    required Widget main,
    required Widget settings,
    required Widget about,
  }) => ViewCollection(
    views: [
      View(
        key: const ValueKey('main-window'),
        view: _main,
        child: FocusScope(node: _mainScope, child: main),
      ),
      for (final entry in _windows.entries)
        RegularWindow(
          key: ValueKey(entry.value.rootView.viewId),
          controller: entry.value,
          child: FocusScope(
            node: _scopes[entry.key]!,
            child: !_open.contains(entry.key)
                ? const SizedBox.shrink()
                : switch (entry.key) {
                    _AuxiliaryWindow.settings => settings,
                    _AuxiliaryWindow.about => about,
                  },
          ),
        ),
    ],
  );

  /// The process ends with the app; its windows are not destroyed (see above).
  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    onCloseSettings = null;
    onCloseAbout = null;
    _open.clear();
    unawaited(_mainFocus?.cancel());
    _mainScope.dispose();
    for (final scope in _scopes.values) {
      scope.dispose();
    }
    super.dispose();
  }
}
