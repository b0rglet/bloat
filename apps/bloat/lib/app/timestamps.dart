import 'package:cupertino_ui/cupertino_ui.dart';

import '../core/appearance.dart';
import 'theme.dart';

/// Dates always include their year and use the device's local timezone.
String bloatDate(DateTime date) {
  final local = date.toLocal();
  final year = local.year < 0
      ? '-${(-local.year).toString().padLeft(4, '0')}'
      : local.year.toString().padLeft(4, '0');
  return '$year-${_two(local.month)}-${_two(local.day)}';
}

bool bloatUses24HourTime(BuildContext context) =>
    switch (BloatTheme.of(context).preferences.clockFormat) {
      ClockFormat.twentyFourHour => true,
      ClockFormat.twelveHour => false,
      ClockFormat.system =>
        MediaQuery.maybeAlwaysUse24HourFormatOf(context) ?? true,
    };

String bloatTime(BuildContext context, DateTime date, {bool? showSeconds}) {
  final local = date.toLocal();
  final seconds =
      showSeconds ?? BloatTheme.of(context).preferences.showMessageSeconds;
  final use24HourTime = bloatUses24HourTime(context);
  final hour = use24HourTime
      ? _two(local.hour)
      : '${local.hour % 12 == 0 ? 12 : local.hour % 12}';
  final time =
      '$hour:${_two(local.minute)}'
      '${seconds ? ':${_two(local.second)}' : ''}';
  if (use24HourTime) return time;
  final labels = CupertinoLocalizations.of(context);
  return '$time ${local.hour < 12 ? labels.anteMeridiemAbbreviation : labels.postMeridiemAbbreviation}';
}

String bloatTimestamp(
  BuildContext context,
  DateTime date, {
  bool? showDate,
  bool? showSeconds,
}) {
  final includeDate =
      showDate ?? BloatTheme.of(context).preferences.showMessageDates;
  final time = bloatTime(context, date, showSeconds: showSeconds);
  return includeDate ? '${bloatDate(date)} $time' : time;
}

String _two(int value) => value.toString().padLeft(2, '0');
