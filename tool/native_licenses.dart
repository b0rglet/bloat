import 'lib/native_licenses.dart';
import 'lib/tool_runtime.dart';

Future<void> main(List<String> args) => toolMain(() async {
  if (args.isEmpty) {
    await checkNativeLicenses();
  } else if (args.length == 1 && args.single == '--generate') {
    await generateNativeLicenses();
  } else {
    throw const ToolFailure(
      'Usage: dart tool/native_licenses.dart [--generate]',
      exitCode: 2,
    );
  }
});
