import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:test/test.dart';

import 'audit_android_apk.dart';
import 'lib/tool_runtime.dart';

void main() {
  const arm = [127, 69, 76, 70, 2, 1], x64 = [127, 69, 76, 70, 2, 2];
  final lock = {
    'aarch64-linux-android/libbloat_core.so': sha256.convert(arm).toString(),
    'aarch64-linux-android/symbols/libbloat_core.so': 'unstripped',
    'x86_64-linux-android/libbloat_core.so': sha256.convert(x64).toString(),
  };
  Archive package(Map<String, List<int>> entries) {
    final archive = Archive();
    for (final MapEntry(key: name, value: bytes) in entries.entries) {
      archive.add(ArchiveFile.bytes(name, bytes));
    }
    // A real package round-trips through the zip format.
    return ZipDecoder().decodeBytes(ZipEncoder().encodeBytes(archive));
  }

  Matcher fails(String message) => throwsA(
    isA<ToolFailure>().having((e) => e.message, 'message', contains(message)),
  );

  test('APKs and app bundles match the stripped lock entries', () {
    expect(
      auditAndroidPackage(
        package({
          'classes.dex': [0],
          'lib/arm64-v8a/libbloat_core.so': arm,
          'lib/arm64-v8a/libflutter.so': [1],
          'lib/x86_64/libbloat_core.so': x64,
        }),
        lock,
      ),
      {
        'lib/arm64-v8a/libbloat_core.so': 'aarch64-linux-android',
        'lib/x86_64/libbloat_core.so': 'x86_64-linux-android',
      },
    );
    expect(
      auditAndroidPackage(
        package({'base/lib/arm64-v8a/libbloat_core.so': arm}),
        lock,
      ),
      {'base/lib/arm64-v8a/libbloat_core.so': 'aarch64-linux-android'},
    );
  });

  test('a library packaging changed is refused', () {
    expect(
      () => auditAndroidPackage(
        package({
          'lib/arm64-v8a/libbloat_core.so': arm,
          'lib/x86_64/libbloat_core.so': arm,
        }),
        lock,
      ),
      fails('lib/x86_64/libbloat_core.so differs from dnix.lock'),
    );
  });

  test('missing, unknown or misplaced libraries are refused', () {
    expect(
      () => auditAndroidPackage(
        package({
          'classes.dex': [0],
        }),
        lock,
      ),
      fails('no Matrix library'),
    );
    expect(
      () => auditAndroidPackage(
        package({'lib/armeabi-v7a/libbloat_core.so': arm}),
        lock,
      ),
      fails('no Matrix library for armeabi-v7a'),
    );
    expect(
      () =>
          auditAndroidPackage(package({'assets/libbloat_core.so': arm}), lock),
      fails('Unexpected Matrix library location'),
    );
    expect(
      () => auditAndroidPackage(package({'lib/x86_64/libbloat_core.so': x64}), {
        'aarch64-linux-android/libbloat_core.so': lock.values.first,
      }),
      fails('no entry for x86_64-linux-android'),
    );
  });
}
