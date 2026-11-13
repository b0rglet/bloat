import 'dart:async';
import 'dart:ui' as ui;

import 'package:bloat/app/app_windows.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

// Real secondary framework views, following Flutter's multi-view fixtures.
// The test engine owns only its implicit native view, so these secondary
// views must not submit their scene or semantics to that engine surface.
class FakeAppView extends TestFlutterView {
  FakeAppView(TestFlutterView main, this.viewId, Size size)
    : super(
        view: main,
        platformDispatcher: main.platformDispatcher,
        display: main.display,
      ) {
    devicePixelRatio = 1;
    physicalSize = size;
  }

  @override
  final int viewId;
  @override
  void render(ui.Scene scene, {ui.Size? size}) {}
  @override
  void updateSemantics(ui.SemanticsUpdate update) {}
}

class FakeAppWindows extends AppWindows {
  FakeAppWindows(this.main);
  final TestFlutterView main;
  FakeAppView? settings, about;
  int showCalls = 0, creations = 0, closeCalls = 0;
  int aboutShowCalls = 0, aboutCreations = 0, aboutCloseCalls = 0;
  int mainShows = 0;
  bool mainVisible = true;
  bool failNextSettings = false, failNextMain = false, failNextAbout = false;
  Completer<void>? bindGate, hideGate, releaseGate;
  Completer<void>? aboutBindGate, aboutHideGate, aboutReleaseGate;
  Future<void> _operations = Future.value();
  Future<void> _aboutOperations = Future.value();
  final appearances = <({bool dark, int backgroundArgb})>[];

  @override
  bool get settingsOpen => settings != null;
  @override
  int? get settingsViewId => settings?.viewId;
  @override
  bool get aboutOpen => about != null;
  @override
  int? get aboutViewId => about?.viewId;
  @override
  Future<void> showMain() async {
    mainShows++;
    if (failNextMain) {
      failNextMain = false;
      throw PlatformException(code: 'fixture-main-reveal-failed');
    }
    mainVisible = true;
  }

  @override
  Future<void> hideMain() async => mainVisible = false;

  Future<void> _enqueue(Future<void> Function() action) {
    final next = _operations.then((_) => action());
    _operations = next.catchError((Object _) {});
    return next;
  }

  Future<void> _enqueueAbout(Future<void> Function() action) {
    final next = _aboutOperations.then((_) => action());
    _aboutOperations = next.catchError((Object _) {});
    return next;
  }

  @override
  Future<void> showSettings() => _enqueue(() async {
    showCalls++;
    if (failNextSettings) {
      failNextSettings = false;
      throw PlatformException(code: 'fixture-window-open-failed');
    }
    if (settings != null) return;
    await bindGate?.future;
    settings = FakeAppView(main, 100 + creations++, const Size(620, 740));
    notifyListeners();
  });

  @override
  Future<void> closeSettings() => _enqueue(() async {
    if (settings == null) return;
    closeCalls++;
    await hideGate?.future;
    settings = null;
    notifyListeners();
    await releaseGate?.future;
  });

  @override
  Future<void> showAbout() => _enqueueAbout(() async {
    aboutShowCalls++;
    if (failNextAbout) {
      failNextAbout = false;
      throw PlatformException(code: 'fixture-about-open-failed');
    }
    if (about != null) return;
    await aboutBindGate?.future;
    about = FakeAppView(main, 1000 + aboutCreations++, const Size(620, 700));
    notifyListeners();
  });

  @override
  Future<void> closeAbout() => _enqueueAbout(() async {
    if (about == null) return;
    aboutCloseCalls++;
    await aboutHideGate?.future;
    about = null;
    notifyListeners();
    await aboutReleaseGate?.future;
  });

  @override
  Future<void> setAppearance({
    required bool dark,
    required int backgroundArgb,
    bool glass = false,
  }) async {
    appearances.add((dark: dark, backgroundArgb: backgroundArgb));
  }

  @override
  Widget buildWindows({
    required Widget main,
    required Widget settings,
    required Widget about,
  }) => ViewCollection(
    views: [
      View(
        key: const ValueKey('fixture-main-window'),
        view: this.main,
        child: main,
      ),
      if (this.settings case final view?)
        View(
          key: ValueKey(('fixture-settings-window', view.viewId)),
          view: view,
          child: settings,
        ),
      if (this.about case final view?)
        View(
          key: ValueKey(('fixture-about-window', view.viewId)),
          view: view,
          child: about,
        ),
    ],
  );
}
