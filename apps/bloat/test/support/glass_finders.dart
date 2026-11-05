import 'package:flutter_test/flutter_test.dart';
import 'package:glass/glass.dart';

Finder findGlassTooltip(String message) =>
    find.byWidgetPredicate((w) => w is GlassTooltip && w.message == message);
