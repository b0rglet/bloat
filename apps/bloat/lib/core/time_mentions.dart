/// Times a message states with an unambiguous zone, and what they are in the
/// reader's zone. Only UTC, GMT, Z and numeric offsets count: abbreviations
/// such as CST or IST name different offsets in different places.
library;

import 'package:flutter/foundation.dart';

typedef CalendarDate = ({int year, int month, int day});
typedef ClockTime = ({int hour, int minute, int second});

/// A point in time, or a range, written with its zone.
@immutable
class StatedTime {
  const StatedTime({
    required this.start,
    required this.end,
    required this.from,
    required this.offset,
    this.date,
    this.until,
  });

  /// The UTF-16 range of the written time, its zone included.
  final int start, end;
  final ClockTime from;

  /// The end of a written range such as `16:00–18:00 UTC`, on the same day
  /// or, when it is earlier than [from], the next.
  final ClockTime? until;

  /// The stated zone's offset from UTC.
  final Duration offset;

  /// The written calendar date. Without one, no date is assumed.
  final CalendarDate? date;

  /// The instant, when the date is written.
  DateTime? get instant => date == null ? null : _instant(date!, from);

  /// The range's end instant, when the date is written.
  DateTime? get untilInstant {
    if (date == null || until == null) return null;
    final end = _instant(date!, until!);
    return end.isBefore(instant!) ? end.add(const Duration(days: 1)) : end;
  }

  DateTime _instant(CalendarDate date, ClockTime clock) => DateTime.utc(
    date.year,
    date.month,
    date.day,
    clock.hour,
    clock.minute,
    clock.second,
  ).subtract(offset);
}

final _digit = RegExp(r'\d');
const _clock =
    r'\d{1,2}(?::\d{2}(?::\d{2}(?:[.,]\d{1,9})?)?)?(?:\s?[ap]\.?m\.?)?';
final _stated = RegExp(
  r'(?<![\w:.+\-/−])'
  r'(?:(?<date>\d{4}-\d{2}-\d{2})(?<joint>[T ]))?'
  '(?<from>$_clock)'
  '(?:(?<dash>\\s?[-–—]\\s?|\\s+to\\s+)(?<until>$_clock))?'
  r'(?<zone>Z|\s?(?:UTC|GMT)(?:[+\-−]\d{1,2}(?::?\d{2})?)?|\s?[+\-−]\d{2}:?\d{2})'
  r'(?![\w])',
  caseSensitive: false,
);
final _clockParts = RegExp(
  r'^(\d{1,2})(?::(\d{2})(?::(\d{2})(?:[.,]\d+)?)?)?(?:\s?([ap])\.?m\.?)?$',
  caseSensitive: false,
);
final _zoneParts = RegExp(
  r'^\s?(?:(UTC|GMT)|(?=[+\-−]))(?:([+\-−])(\d{1,2})(?::?(\d{2}))?)?$',
  caseSensitive: false,
);
final _attribute = RegExp(
  r'^\s*(\d{4}-\d{2}-\d{2})[T ](\d{2}:\d{2}(?::\d{2}(?:\.\d{1,9})?)?)\s*'
  r'(Z|[+\-]\d{2}:?\d{2})\s*$',
  caseSensitive: false,
);

/// The times stated in [text], at most [limit]. A candidate that does not
/// read one way only, such as `12pm`, `UTC+20` or a bare hour, is skipped as
/// a whole, so part of it is never converted on its own.
List<StatedTime> statedTimes(String text, {int limit = 16}) {
  if (!text.contains(_digit)) return const [];
  final result = <StatedTime>[];
  for (final match in _stated.allMatches(text)) {
    if (result.length >= limit) break;
    final stated = _read(match);
    if (stated != null) result.add(stated);
  }
  return result;
}

/// The time a `<time datetime>` attribute states, when it has a date, a time
/// and a zone. HTML also allows dates, times or durations alone; those are
/// not one instant, so they get nothing.
StatedTime? statedTimeAttribute(String value) {
  final match = _attribute.firstMatch(value);
  if (match == null) return null;
  final date = _date(match.group(1)!);
  final clock = _clockValue(match.group(2)!);
  final offset = _offset(match.group(3)!);
  if (date == null || clock == null || offset == null) return null;
  return StatedTime(
    start: 0,
    end: 0,
    from: clock.time,
    offset: offset,
    date: date,
  );
}

StatedTime? _read(RegExpMatch match) {
  final dateText = match.namedGroup('date');
  final date = dateText == null ? null : _date(dateText);
  if (dateText != null && date == null) return null;
  final zone = match.namedGroup('zone')!;
  final offset = _offset(zone);
  if (offset == null) return null;
  final untilText = match.namedGroup('until');
  final numeric = !zone.trim().toUpperCase().startsWith(RegExp('UTC|GMT|Z'));
  // A bare offset reads as one only in an ISO date-time such as
  // 2026-12-05T16:00-06:00. After a space, or in `2026-12-05 10:00-11:00`,
  // it could as well be the end of a range, so it is not read at all.
  if (numeric &&
      (date == null ||
          match.namedGroup('joint')!.toUpperCase() != 'T' ||
          zone.startsWith(RegExp(r'\s')) ||
          untilText != null)) {
    return null;
  }
  final from = _clockValue(match.namedGroup('from')!);
  final until = untilText == null ? null : _clockValue(untilText);
  if (from == null || untilText != null && until == null) return null;
  if (zone == 'Z' || zone == 'z') {
    if (from.meridiem != null || until?.meridiem != null) return null;
  }
  if (date != null && (from.meridiem != null || from.bareHour)) return null;
  var start = from;
  if (until == null) {
    if (from.bareHour) return null;
  } else {
    if (until.bareHour) return null;
    if (from.meridiem == null && until.meridiem != null) {
      // `4-6pm` shares the second meridiem only when that keeps the order;
      // `11-1pm` could mean 11 am or pm, so it is skipped.
      final shared = _clockValue(
        '${match.namedGroup('from')}${until.meridiem}m',
      );
      if (shared == null || shared.minutes >= until.minutes) return null;
      start = shared;
    } else if (from.meridiem != null && until.meridiem == null ||
        from.bareHour) {
      return null;
    }
  }
  return StatedTime(
    start: match.start,
    end: match.end,
    from: start.time,
    until: until?.time,
    offset: offset,
    date: date,
  );
}

CalendarDate? _date(String text) {
  final parts = text.split('-').map(int.parse).toList();
  final (year, month, day) = (parts[0], parts[1], parts[2]);
  if (month < 1 || month > 12 || day < 1) return null;
  if (day > DateTime.utc(year, month + 1, 0).day) return null;
  return (year: year, month: month, day: day);
}

class _Clock {
  const _Clock(this.time, {this.meridiem, this.bareHour = false});
  final ClockTime time;
  final String? meridiem;
  final bool bareHour;
  int get minutes => time.hour * 60 + time.minute;
}

_Clock? _clockValue(String text) {
  final parts = _clockParts.firstMatch(text.trim());
  if (parts == null) return null;
  var hour = int.parse(parts.group(1)!);
  final minute = int.parse(parts.group(2) ?? '0');
  final second = int.parse(parts.group(3) ?? '0');
  final meridiem = parts.group(4)?.toLowerCase();
  if (minute > 59 || second > 59) return null;
  if (meridiem != null) {
    // 12 am and 12 pm are read both ways; 00:00 and 12:00 are not.
    if (hour < 1 || hour > 11) return null;
    if (meridiem == 'p') hour += 12;
  } else if (hour > 23) {
    return null;
  }
  return _Clock(
    (hour: hour, minute: minute, second: second),
    meridiem: meridiem,
    bareHour: parts.group(2) == null && meridiem == null,
  );
}

Duration? _offset(String zone) {
  final text = zone.trim();
  if (text.toUpperCase() == 'Z') return Duration.zero;
  final parts = _zoneParts.firstMatch(text);
  if (parts == null) return null;
  if (parts.group(2) == null) return Duration.zero;
  final hours = int.parse(parts.group(3)!);
  final minutes = int.parse(parts.group(4) ?? '0');
  if (minutes > 59 || hours > 14 || hours == 14 && minutes > 0) return null;
  final value = Duration(hours: hours, minutes: minutes);
  return parts.group(2) == '+' ? value : -value;
}

/// `UTC+05:45`, `UTC-06:00` or `UTC+00:00`.
String utcOffsetLabel(Duration offset) {
  final minutes = offset.inMinutes.abs();
  return 'UTC${offset.isNegative ? '-' : '+'}'
      '${_two(minutes ~/ 60)}:${_two(minutes % 60)}';
}

const weekdayNames = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];

/// `Fri 2026-12-05` for the calendar fields of [date].
String weekdayAndDate(DateTime date) =>
    '${weekdayNames[date.weekday - 1]} ${date.year.toString().padLeft(4, '0')}'
    '-${_two(date.month)}-${_two(date.day)}';

String _two(int value) => value.toString().padLeft(2, '0');

/// What a stated time is for the reader: a short note shown after it and the
/// details its tooltip gives, the UTC equivalent first.
typedef TimeDescription = ({String note, String details});

/// Describes [time] for a reader whose zone has the offset [offsetAt] gives
/// for an instant. [clock] formats a wall-clock time in the reader's style.
/// A time without a date uses the reader's offset at [now]; when the zone
/// changes its clocks, the details give the other result too.
TimeDescription describeStatedTime(
  StatedTime time, {
  required String Function(ClockTime clock) clock,
  required DateTime now,
  Duration Function(DateTime instant)? offsetAt,
}) {
  final zoneAt = offsetAt ?? (instant) => instant.toLocal().timeZoneOffset;
  if (time.instant case final start?) {
    final end = time.untilInstant;
    final zone = zoneAt(start);
    final local = start.add(zone);
    final written = time.date!;
    final sameDay =
        local.year == written.year &&
        local.month == written.month &&
        local.day == written.day;
    String at(DateTime fields, {required bool dated}) {
      final value = clock((
        hour: fields.hour,
        minute: fields.minute,
        second: fields.second,
      ));
      return dated ? '${weekdayAndDate(fields)} $value' : value;
    }

    var note = at(local, dated: !sameDay);
    var utc = at(start, dated: true);
    if (end != null) {
      final localEnd = end.add(zoneAt(end));
      final endSameDay =
          localEnd.year == local.year &&
          localEnd.month == local.month &&
          localEnd.day == local.day;
      note += '–${at(localEnd, dated: !endSameDay)}';
      final utcSameDay =
          end.year == start.year &&
          end.month == start.month &&
          end.day == start.day;
      utc += '–${at(end, dated: !utcSameDay)}';
    }
    final endZone = end == null ? zone : zoneAt(end);
    return (
      note: '$note your time',
      details: [
        '$utc UTC',
        'Your zone: ${utcOffsetLabel(zone)}'
            '${endZone == zone ? '' : ' to ${utcOffsetLabel(endZone)}'}',
      ].join('\n'),
    );
  }

  (String, int) shifted(ClockTime value, Duration from, Duration to) {
    final total =
        value.hour * 60 + value.minute - from.inMinutes + to.inMinutes;
    final days = total < 0 ? -((-total + 1439) ~/ 1440) : total ~/ 1440;
    final minutes = total - days * 1440;
    return (
      clock((hour: minutes ~/ 60, minute: minutes % 60, second: value.second)),
      days,
    );
  }

  String range(Duration to) {
    final (start, startDays) = shifted(time.from, time.offset, to);
    final until = time.until;
    if (until == null) return '$start${_days(startDays)}';
    final wraps =
        until.hour * 60 + until.minute < time.from.hour * 60 + time.from.minute;
    final (end, endDays) = shifted(
      until,
      time.offset - (wraps ? const Duration(days: 1) : Duration.zero),
      to,
    );
    // A shift both ends share is said once, after the range.
    return startDays == endDays
        ? '$start–$end${_days(endDays)}'
        : '$start${_days(startDays)}–$end${_days(endDays)}';
  }

  final current = zoneAt(now);
  final local = range(current);
  final january = zoneAt(DateTime.utc(now.year));
  final july = zoneAt(DateTime.utc(now.year, 7));
  final other = january == july ? null : (current == january ? july : january);
  return (
    note: '$local${local.contains(' day') ? ',' : ''} your time',
    details: [
      '${range(Duration.zero)} UTC',
      'Your zone: ${utcOffsetLabel(current)}',
      if (other != null)
        'No date is given, so this uses your current offset. '
            'At ${utcOffsetLabel(other)} it is ${range(other)}.',
    ].join('\n'),
  );
}

String _days(int days) => switch (days) {
  0 => '',
  1 => ' next day',
  -1 => ' previous day',
  > 1 => ' $days days later',
  _ => ' ${-days} days earlier',
};
