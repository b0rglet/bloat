import 'package:flutter/widgets.dart';

/// App-owned windows share one account/session owner above their widget trees.
/// The platform implementation owns native controllers, never account state.
abstract class AppWindows extends ChangeNotifier {
  Future<void> Function()? onCloseSettings;

  bool get settingsOpen;
  int? get settingsViewId;
  Future<void> showMain();
  Future<void> hideMain();
  Future<void> showSettings();
  Future<void> closeSettings();
  Future<void> setAppearance({required bool dark, required int backgroundArgb});

  Widget buildWindows({required Widget main, required Widget settings});
}
