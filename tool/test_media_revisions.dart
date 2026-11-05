/// Run the public ABI media regression through its package's native hook.
library;

import 'dart:io';

import 'lib/tool_runtime.dart';

Future<void> main() => toolMain(
  () => runChecked([
    'dart',
    'run',
    'tool/media_revisions_probe.dart',
  ], cwd: Directory('${repoRoot.path}/packages/bloat_matrix')),
);
