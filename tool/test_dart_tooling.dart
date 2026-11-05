import 'dart:io';

import 'package:test/test.dart';

import 'lib/tool_runtime.dart';

void main() {
  test('project tooling has no Python sources, dependency locks or launchers', () async {
    final offenders = <String>[];
    for (final relative in ['tool', 'packages/bloat_matrix/tool']) {
      await for (final entry in Directory(
        '${repoRoot.path}/$relative',
      ).list(recursive: true)) {
        if (entry is! File) continue;
        final name = entry.path.substring(repoRoot.path.length + 1);
        if (name.endsWith('.py') ||
            name.endsWith('.pyc') ||
            name.endsWith('.requirements.txt')) {
          offenders.add(name);
        } else if (name.endsWith('.sh')) {
          final script = await entry.readAsString();
          if (RegExp(
            r'(^|\n)\s*(?:exec\s+)?(?:\S*/)?python(?:[23](?:\.\d+)?)?\b',
          ).hasMatch(script)) {
            offenders.add(name);
          }
        }
      }
    }
    expect(
      offenders..sort(),
      isEmpty,
      reason:
          'Supported local tools and server fixtures must run without Python.',
    );
  });
}
