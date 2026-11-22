import 'dart:async';
import 'dart:io';

import 'app/bloat_app.dart';
import 'app/native_widgets.dart';
import 'core/windows_failed_sign_in_cleanup.dart';
import 'platform/macos_app_windows.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  if (Platform.isWindows) unawaited(resumeWindowsSignInCleanupAtStartup());
  PaintingBinding.instance.imageCache.maximumSizeBytes = 64 * 1024 * 1024;
  final windows = await openAppWindows();
  if (windows == null) {
    runApp(const BloatApp());
  } else {
    runWidget(BloatApp(windows: windows));
  }
}
