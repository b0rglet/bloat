import 'package:test/test.dart';

import 'lib/native_windows.dart';

void main() {
  test(
    'option values ending in dart do not replace the application target',
    () {
      for (final option in [
        '--dart-define',
        '--dart-define-from-file',
        '--flavor',
        '--build-name',
        '--build-number',
        '--driver',
      ]) {
        expect(flutterTargetsMain([option, 'settings.dart']), isTrue);
        expect(
          flutterTargetsMain([
            'flutter',
            'run',
            '-d',
            'macos',
            option,
            'settings.dart',
          ]),
          isTrue,
        );
      }
      expect(
        flutterTargetsMain(['--dart-define', 'CONFIG=settings.dart']),
        isTrue,
      );
      expect(
        flutterTargetsMain([
          '--dart-define',
          'CONFIG=settings.dart',
          '--target=lib/dev/probe.dart',
        ]),
        isFalse,
      );
    },
  );
  for (final command in [
    [
      'flutter',
      'test',
      'integration_test/bridge_smoke_test.dart',
      '-d',
      'macos',
    ],
    [
      'flutter',
      'drive',
      '--device-id=macos',
      '--target=integration_test/performance_test.dart',
    ],
    [
      'flutter',
      'run',
      '-d',
      'macos',
      '--profile',
      '--target=lib/dev/retention_probe.dart',
    ],
    [
      'flutter',
      'build',
      'macos',
      '--release',
      '-t',
      'lib/dev/alpha_upgrade_probe.dart',
    ],
    ['flutter', 'run', '-dmacos', '--target=lib/dev/probe.dart'],
    ['flutter', 'run', '-d', 'macos', '-tlib/dev/probe.dart'],
    ['flutter', 'run', '-dmacos', '-tlib/dev/probe.dart'],
  ]) {
    test('implicit fixture startup for ${command.join(' ')}', () {
      final original = {'UNCHANGED': 'value'};
      final actual = nativeWindowBuildEnvironment(command, original)!;
      expect(actual, {
        ...original,
        nativeWindowsBuildSetting: 'NO',
        'BLOAT_CODE_SIGN_IDENTITY': '-',
        'FLUTTER_XCODE_BLOAT_LOCAL_SIGNING_IDENTITY': '-',
        'FLUTTER_XCODE_CODE_SIGN_IDENTITY': '-',
      });
      expect(original, {'UNCHANGED': 'value'});
      expect(
        nativeWindowBuildEnvironment(command, {
          ...original,
          nativeWindowsBuildSetting: 'YES',
        })?[nativeWindowsBuildSetting],
        'YES',
      );
    });
  }

  test('normal app and other platforms keep their environment', () {
    final original = {'UNCHANGED': 'value'};
    for (final command in [
      ['flutter', '--version', '--machine'],
      ['flutter', 'test'],
      ['flutter', 'run', '-d', 'macos'],
      ['flutter', 'build', 'macos', '--target=lib/main.dart'],
      ['flutter', 'build', 'macos', '-tlib/main.dart'],
      ['flutter', 'run', '-dmacos', '-tlib/main.dart'],
      [
        'flutter',
        'run',
        '-d',
        'macos',
        '--target=/repo/apps/bloat/lib/main.dart',
      ],
      [
        'flutter',
        'test',
        'integration_test/bridge_smoke_test.dart',
        '-d',
        'windows',
      ],
      ['dart', 'test'],
    ]) {
      expect(
        identical(nativeWindowBuildEnvironment(command, original), original),
        isTrue,
        reason: command.join(' '),
      );
    }
  });
}
