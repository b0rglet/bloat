/// Real device-removal attempts through the package's verified native hook.
library;

import 'dart:io';

import 'lib/tool_runtime.dart';

Future<void> main() => toolMain(
  () => runChecked([
    'dart',
    'run',
    'tool/device_removal_probe.dart',
  ], cwd: Directory('${repoRoot.path}/packages/bloat_matrix')),
);
