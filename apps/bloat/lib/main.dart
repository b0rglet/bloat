import 'app/native_widgets.dart';

import 'app/bloat_app.dart';
import 'platform/macos_app_windows.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  PaintingBinding.instance.imageCache.maximumSizeBytes = 64 * 1024 * 1024;
  final windows = await openAppWindows();
  if (windows == null) {
    runApp(const BloatApp());
  } else {
    runWidget(BloatApp(windows: windows));
  }
}
