import 'dart:async';

import 'package:test/test.dart';

import 'android_integration_test.dart';

void main() {
  const interval = Duration(milliseconds: 1);

  test('grants as soon as the app is installed', () async {
    var calls = 0;
    final done = Completer<void>();
    final granted = await grantOnceInstalled(
      () async => ++calls == 3,
      done.future,
      interval: interval,
    );
    expect(granted, isTrue);
    expect(calls, 3);
  });

  test(
    'stops asking when the test run ends without an installed app',
    () async {
      var calls = 0;
      final done = Completer<void>();
      final granted = grantOnceInstalled(
        () async {
          if (++calls == 2) done.complete();
          return false;
        },
        done.future,
        interval: interval,
      );
      expect(await granted, isFalse);
      expect(calls, 2);
    },
  );

  test('a failed test run also ends the grant without an error', () async {
    final done = Completer<void>();
    final granted = grantOnceInstalled(
      () async => false,
      done.future,
      interval: interval,
    );
    done.completeError(StateError('flutter test failed'));
    expect(await granted, isFalse);
  });
}
