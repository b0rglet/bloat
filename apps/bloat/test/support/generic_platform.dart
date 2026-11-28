import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

/// Flutter runs tests as Android unless a test names another platform. Until
/// Android became a mobile target, Bloat treated that default as a generic
/// desktop: no mobile shell and no platform-specific desktop service. Tests
/// written for that path name Fuchsia instead, which takes the same branches.
const genericPlatform = TargetPlatform.fuchsia;

/// Runs this file's plain tests on [genericPlatform]. Call it first in main()
/// and declare widget tests with [genericTestWidgets], which resets the
/// override before Flutter checks that a widget test left it unset.
void useGenericPlatform() {
  setUp(() => debugDefaultTargetPlatformOverride = genericPlatform);
  tearDown(() => debugDefaultTargetPlatformOverride = null);
}

/// [testWidgets] on [genericPlatform], unless a [variant], a setUp or the test
/// itself chooses a platform.
void genericTestWidgets(
  String description,
  WidgetTesterCallback callback, {
  bool? skip,
  Timeout? timeout,
  bool semanticsEnabled = true,
  TestVariant<Object?> variant = const DefaultTestVariant(),
  dynamic tags,
  int? retry,
}) => testWidgets(
  description,
  (tester) async {
    debugDefaultTargetPlatformOverride ??= genericPlatform;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    await callback(tester);
  },
  skip: skip,
  timeout: timeout,
  semanticsEnabled: semanticsEnabled,
  variant: variant,
  tags: tags,
  retry: retry,
);
