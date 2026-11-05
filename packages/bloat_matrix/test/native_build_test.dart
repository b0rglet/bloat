import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

import '../tool/native_build.dart';

void main() {
  late Directory root;
  setUp(() => root = Directory.systemTemp.createTempSync('bloat-build-test-'));
  tearDown(() => root.deleteSync(recursive: true));

  test(
    'SDK patch and header sources are covered by the native input fingerprint',
    () {
      for (final name in [
        'rust/src/lib.rs',
        'rust/vendor/matrix-sdk-common/src/task_monitor.rs',
        'rust/include/bloat_matrix.h',
        'rust/patches/matrix-sdk-common.patch',
        'rust/target/ignored',
      ]) {
        File('${root.path}/$name')
          ..createSync(recursive: true)
          ..writeAsStringSync('fixture');
      }
      final names = nativeInputs(root)
          .map((uri) => uri.path.substring(root.uri.path.length))
          .toSet();
      expect(
        names,
        contains('rust/vendor/matrix-sdk-common/src/task_monitor.rs'),
      );
      expect(names, contains('rust/include/bloat_matrix.h'));
      expect(names, contains('rust/patches/matrix-sdk-common.patch'));
      expect(names, isNot(contains('rust/target/ignored')));
    },
  );

  test('missing lock fails before invoking Nix', () async {
    await expectLater(
      buildVerified(root, 'aarch64-apple-darwin', root),
      throwsA(
        isA<NativeBuildFailure>().having(
          (e) => e.message,
          'message',
          contains('dnix.lock is missing'),
        ),
      ),
    );
  });

  test(
    'inconsistent release cannot disable native hash verification',
    () async {
      File('${root.path}/dnix.lock').writeAsStringSync(
        jsonEncode({'release': 'invalid', 'files': <String, String>{}}),
      );
      await expectLater(
        buildVerified(root, 'aarch64-apple-darwin', root),
        throwsA(
          isA<NativeBuildFailure>().having(
            (e) => e.message,
            'message',
            contains('inconsistent release hash'),
          ),
        ),
      );
    },
  );

  test('unrecorded target fails without a prebuilt or dev fallback', () async {
    final files = <String, String>{};
    File('${root.path}/dnix.lock').writeAsStringSync(
      jsonEncode({'release': releaseId(files), 'files': files}),
    );
    await expectLater(
      buildVerified(root, 'x86_64-unknown-linux-gnu', root),
      throwsA(
        isA<NativeBuildFailure>().having(
          (e) => e.message,
          'message',
          contains('No verified native hash'),
        ),
      ),
    );
  });
}
