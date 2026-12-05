import 'package:bloat/core/appearance.dart';
import 'package:bloat/platform/app_preferences.dart';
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
      'showMessageDates': false,
      'showMessageSeconds': false,
      'clockFormat': 'twelveHour',
    }).toJson();
    expect(value['messageTextSize'], 18);
    expect(value['density'], 'comfortable');
    expect(value['sendKey'], 'modifiedEnter');
    expect(value['showMessageDates'], isFalse);
    expect(value['showMessageSeconds'], isFalse);
    expect(value['clockFormat'], 'twelveHour');
  });

  test('deleted messages stay hidden unless the setting was saved on', () {
    expect(AppearancePreferences.fromJson({}).showDeletedMessages, isFalse);
    final on = const AppearancePreferences().copyWith(
      showDeletedMessages: true,
    );
    expect(on.toJson()['showDeletedMessages'], isTrue);
    expect(
      AppearancePreferences.fromJson(on.toJson()).showDeletedMessages,
      isTrue,
    );
  });

  test('local times show unless the setting was saved off', () {
    expect(AppearancePreferences.fromJson({}).showLocalTimes, isTrue);
    final off = const AppearancePreferences().copyWith(showLocalTimes: false);
    expect(off.toJson()['showLocalTimes'], isFalse);
    expect(
      AppearancePreferences.fromJson(off.toJson()).showLocalTimes,
      isFalse,
    );
  });

  test('old workspaces default to full dates, seconds and 24-hour time', () {
    final value = AppearancePreferences.fromJson({});
    expect(value.showMessageDates, isTrue);
    expect(value.showMessageSeconds, isTrue);
    expect(value.clockFormat, ClockFormat.twentyFourHour);
    expect(
      AppearancePreferences.fromJson({'clockFormat': 'unknown'}).clockFormat,
      ClockFormat.twentyFourHour,
    );
    for (final format in ClockFormat.values) {
      final changed = value.copyWith(
        showMessageDates: false,
        showMessageSeconds: false,
        clockFormat: format,
      );
      final restored = AppearancePreferences.fromJson(changed.toJson());
      expect(restored.showMessageDates, isFalse);
      expect(restored.showMessageSeconds, isFalse);
      expect(restored.clockFormat, format);
      expect(restored.palette, value.palette);
      expect(restored.messageTextSize, value.messageTextSize);
    }
  });

  test('invalid message sizes fail instead of breaking restored layout', () {
    for (final value in [0, 10, 23, double.nan, double.infinity, 'large']) {
      expect(
        () => AppearancePreferences.fromJson({'messageTextSize': value}),
        throwsFormatException,
      );
    }
  });

  test('the zones shared on each account survive serialization', () {
    const id = '0123456789abcdef0123456789abcdef';
    final saved = AppPreferences.fromJson(
      const AppPreferences(timeZoneShares: {id: 'Europe/Berlin'})
          .copyWith()
          .toJson(),
    );
    expect(saved.timeZoneShares, {id: 'Europe/Berlin'});
    // Saved before the field existed.
    final older = const AppPreferences().toJson()..remove('timeZoneShares');
    expect(AppPreferences.fromJson(older).timeZoneShares, isEmpty);
    for (final shares in [
      {'not-an-account': 'Europe/Berlin'},
      {id: ''},
      {id: 'x' * 256},
    ]) {
      expect(
        () => AppPreferences.fromJson(
          const AppPreferences().toJson()..['timeZoneShares'] = shares,
        ),
        throwsFormatException,
        reason: '$shares',
      );
    }
  });
}
