import 'lib/desktop_acceptance.dart';
import 'lib/generated_profile.dart';
import 'lib/tool_runtime.dart';

Future<void> main() =>
    cli(() => withDesktopBuildLock(() => runGeneratedProfile(history: false)));
