import 'package:bloat/core/appearance.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'renamed palettes migrate old workspaces and persist their new names',
    () {
      for (final entry in {
        'matrix': BloatPalette.oneDarkVivid,
        'hacker': BloatPalette.green,
        'ember': BloatPalette.orange,
      }.entries) {
        final restored = AppearancePreferences.fromJson({'palette': entry.key});
        expect(restored.palette, entry.value);
        expect(restored.toJson()['palette'], entry.value.name);
        expect(
          AppearancePreferences.fromJson(restored.toJson()).palette,
          entry.value,
        );
      }
      expect(BloatPalette.fromStoredName('unknown'), BloatPalette.dark);
    },
  );

  test('message preferences survive serialization', () {
    final value = AppearancePreferences.fromJson({
      'palette': 'ember',
      'messageTextSize': 18,
      'density': 'comfortable',
      'sendKey': 'modifiedEnter',
    }).toJson();
    expect(value['messageTextSize'], 18);
    expect(value['density'], 'comfortable');
    expect(value['sendKey'], 'modifiedEnter');
  });

  test('invalid message sizes fail instead of breaking restored layout', () {
    for (final value in [0, 10, 23, double.nan, double.infinity, 'large']) {
      expect(
        () => AppearancePreferences.fromJson({'messageTextSize': value}),
        throwsFormatException,
      );
    }
  });
}
