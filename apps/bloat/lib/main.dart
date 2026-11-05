import 'app/native_widgets.dart';

import 'app/bloat_app.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  PaintingBinding.instance.imageCache.maximumSizeBytes = 64 * 1024 * 1024;
  runApp(const BloatApp());
}
