import 'package:flutter/widgets.dart';

/// App-owned windows share one account/session owner above their widget trees.
/// The platform implementation owns native controllers, never account state.
abstract class AppWindows extends ChangeNotifier {
  Future<void> Function()? onCloseSettings;
  Future<void> Function()? onCloseAbout;

  bool get settingsOpen;
  int? get settingsViewId;
  bool get aboutOpen;
  int? get aboutViewId;
  Future<void> showMain();
  Future<void> hideMain();
  Future<void> showSettings();
  Future<void> closeSettings();
  Future<void> showAbout();
  Future<void> closeAbout();
  Future<void> setAppearance({
    required bool dark,
    required int backgroundArgb,
    bool glass = false,
  });

  Widget buildWindows({
    required Widget main,
    required Widget settings,
    required Widget about,
  });
}
