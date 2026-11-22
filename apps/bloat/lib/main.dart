import 'app/native_widgets.dart';

import 'dart:async';
import 'dart:io';

import 'app/bloat_app.dart';
import 'core/windows_failed_sign_in_cleanup.dart';
import 'platform/linux_app_windows.dart';
import 'platform/macos_app_windows.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  if (Platform.isWindows) unawaited(resumeWindowsSignInCleanupAtStartup());
  PaintingBinding.instance.imageCache.maximumSizeBytes = 64 * 1024 * 1024;
  final windows = Platform.isLinux
      ? await openLinuxAppWindows()
      : await openAppWindows();
  if (windows == null) {
    runApp(const BloatApp());
  } else {
    runWidget(BloatApp(windows: windows));
  }
}
