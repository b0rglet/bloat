import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

bool get usesCommandKey => defaultTargetPlatform == TargetPlatform.macOS;

SingleActivator desktopShortcut(LogicalKeyboardKey key, {bool shift = false}) =>
    SingleActivator(
      key,
      meta: usesCommandKey,
      control: !usesCommandKey,
      shift: shift,
      includeRepeats: false,
    );

String desktopShortcutLabel(String key) =>
    usesCommandKey ? '⌘$key' : 'Ctrl+$key';
