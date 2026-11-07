import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/appearance.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  Future<void> showTimestamp(
    WidgetTester tester,
    DateTime date, {
    AppearancePreferences preferences = const AppearancePreferences(),
    bool system24Hour = false,
    bool? showDate,
    bool? showSeconds,
  }) => tester.pumpWidget(
    BloatApplication(
      theme: bloatTheme(Brightness.dark, preferences: preferences),
      home: Builder(
        builder: (context) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(alwaysUse24HourFormat: system24Hour),
          child: Builder(
            builder: (context) => Text(
              bloatTimestamp(
                context,
                date,
                showDate: showDate,
                showSeconds: showSeconds,
              ),
            ),
          ),
        ),
      ),
    ),
  );

  test('dates include padded month/day and signed or extended years', () {
    expect(bloatDate(DateTime(2026, 1, 3)), '2026-01-03');
    expect(bloatDate(DateTime(7, 1, 3)), '0007-01-03');
    expect(bloatDate(DateTime(-7, 1, 3)), '-0007-01-03');
    expect(bloatDate(DateTime(12345, 1, 3)), '12345-01-03');
  });

  testWidgets(
    'default timestamp includes local date and seconds in 24-hour time',
    (tester) async {
      await showTimestamp(tester, DateTime(2026, 1, 31, 13, 10, 45).toUtc());
      expect(find.text('2026-01-31 13:10:45'), findsOneWidget);
    },
  );

  testWidgets(
    'date and seconds can be hidden and full details explicitly requested',
    (tester) async {
      const preferences = AppearancePreferences(
        showMessageDates: false,
        showMessageSeconds: false,
      );
      final date = DateTime(2026, 1, 31, 13, 10, 45);
      await showTimestamp(tester, date, preferences: preferences);
      expect(find.text('13:10'), findsOneWidget);
      await showTimestamp(
        tester,
        date,
        preferences: preferences,
        showDate: true,
        showSeconds: true,
      );
      expect(find.text('2026-01-31 13:10:45'), findsOneWidget);
    },
  );

  testWidgets('12-hour time distinguishes midnight, noon and evening', (
    tester,
  ) async {
    const preferences = AppearancePreferences(
      showMessageDates: false,
      clockFormat: ClockFormat.twelveHour,
    );
    for (final (hour, expected) in [
      (0, '12:10:45 AM'),
      (12, '12:10:45 PM'),
      (13, '1:10:45 PM'),
      (23, '11:10:45 PM'),
    ]) {
      await showTimestamp(
        tester,
        DateTime(2026, 1, 31, hour, 10, 45),
        preferences: preferences,
        system24Hour: true,
      );
      expect(find.text(expected), findsOneWidget);
    }
  });

  testWidgets(
    '24-hour default remains explicit and system option follows reported preference',
    (tester) async {
      final date = DateTime(2026, 1, 31, 0, 10, 45);
      await showTimestamp(tester, date, system24Hour: false);
      expect(find.text('2026-01-31 00:10:45'), findsOneWidget);
      const preferences = AppearancePreferences(
        clockFormat: ClockFormat.system,
      );
      await showTimestamp(
        tester,
        date,
        preferences: preferences,
        system24Hour: false,
      );
      expect(find.text('2026-01-31 12:10:45 AM'), findsOneWidget);
      await showTimestamp(
        tester,
        date,
        preferences: preferences,
        system24Hour: true,
      );
      expect(find.text('2026-01-31 00:10:45'), findsOneWidget);
    },
  );
}
