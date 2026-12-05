/// `/time`: a point in time the sender writes in their own zone, sent with a
/// date and a UTC offset so that every reader can convert it. Input that
/// could be read more than one way is refused with the reason, never guessed.
library;

import 'time_mentions.dart';

/// A resolved `/time` command.
class TimeCommand {
  const TimeCommand._(this.instant, this.offset, this.message);

  /// The instant, in UTC, whole seconds.
  final DateTime instant;

  /// The offset the time is written in: the sender's at [instant], or the
  /// zone they typed.
  final Duration offset;

  /// The text sent after the time, if any.
  final String? message;

  DateTime get _wall => instant.add(offset);

  String get _clock {
    final wall = _wall;
    return '${_two(wall.hour)}:${_two(wall.minute)}'
        '${wall.second == 0 ? '' : ':${_two(wall.second)}'}';
  }

  /// What every reader sees: `Sat 2026-12-05 16:00 UTC-06:00`.
  String get text =>
      '${weekdayAndDate(_wall)} $_clock ${utcOffsetLabel(offset)}';

  /// The same instant in UTC, for the preview.
  String get utcText {
    final seconds = instant.second == 0 ? '' : ':${_two(instant.second)}';
    return '${weekdayAndDate(instant)} ${_two(instant.hour)}:'
        '${_two(instant.minute)}$seconds UTC';
  }

  /// `2026-12-05T16:00-06:00`: the `<time datetime>` value.
  String get attribute {
    final wall = _wall;
    final minutes = offset.inMinutes.abs();
    return '${wall.year.toString().padLeft(4, '0')}-${_two(wall.month)}-'
        '${_two(wall.day)}T$_clock${offset.isNegative ? '-' : '+'}'
        '${_two(minutes ~/ 60)}:${_two(minutes % 60)}';
  }

  /// What the native layer sends: `/time <attribute>[ | message]`.
  String get command =>
      '/time $attribute${message == null ? '' : ' | $message'}';
}

/// A `/time` argument read as a [TimeCommand], or the reason it was not.
typedef TimeCommandResult = ({TimeCommand? command, String? error});

/// Why `/time` is refused in an edit: edits keep their text as written.
const timeCommandInEdit =
    'An edit keeps its text as written. Use /time in a new message or a '
    'reply.';

/// What `/time` accepts, for its hint.
const timeCommandHelp =
    'Write a date and a time: today 16:00, tomorrow 4pm, 2026-12-05 16:00, '
    'Dec 5 2026 4:30pm, in 2 hours or now. Add UTC, GMT or an offset such as '
    'UTC+2 for a time in that zone. Text after | is sent after the time.';

const _months = {
  'jan': 1,
  'feb': 2,
  'mar': 3,
  'apr': 4,
  'may': 5,
  'jun': 6,
  'jul': 7,
  'aug': 8,
  'sep': 9,
  'oct': 10,
  'nov': 11,
  'dec': 12,
};
const _monthNames =
    r'(jan(?:uary)?|feb(?:ruary)?|mar(?:ch)?|apr(?:il)?|may|june?|july?|'
    r'aug(?:ust)?|sep(?:t(?:ember)?)?|oct(?:ober)?|nov(?:ember)?|dec(?:ember)?)\.?';
const _weekdayNames =
    r'(mon(?:day)?|tue(?:s(?:day)?)?|wed(?:nesday)?|thu(?:r(?:s(?:day)?)?)?|'
    r'fri(?:day)?|sat(?:urday)?|sun(?:day)?)\.?';
const _meridiem = r'([ap])\.?m\.?';

final _parts = <(String, RegExp)>[
  ('relative', RegExp(r'^in\s+(.+)$')),
  ('weekday', RegExp('^$_weekdayNames(?=\\s|,|\$)')),
  ('iso', RegExp(r'^(\d{4})[-/.](\d{1,2})[-/.](\d{1,2})(?=[\sT,]|$)')),
  ('day', RegExp(r'^(today|tomorrow|yesterday)(?=\s|,|$)')),
  (
    'monthFirst',
    RegExp(
      '^$_monthNames\\s+(\\d{1,2})(?:st|nd|rd|th)?(?:,?\\s+(\\d{4}))?(?=\\s|,|\$)',
    ),
  ),
  (
    'dayFirst',
    RegExp(
      '^(\\d{1,2})(?:st|nd|rd|th)?\\s+(?:of\\s+)?$_monthNames(?:,?\\s+(\\d{4}))?(?=\\s|,|\$)',
    ),
  ),
  ('noon', RegExp(r'^noon(?=\s|,|$)')),
  ('midnight', RegExp(r'^midnight(?=\s|,|$)')),
  (
    'clock',
    RegExp(
      '^(\\d{1,2}):(\\d{2})(?::(\\d{2}))?(?:\\s?$_meridiem)?(?=[\\s,z+\\-−]|utc|gmt|\$)',
    ),
  ),
  ('hour', RegExp('^(\\d{1,2})\\s?$_meridiem(?=\\s|,|\$)')),
  (
    'zone',
    RegExp(
      r'^(?:z|(utc|gmt)(?:\s?([+\-−])(\d{1,2})(?::?(\d{2}))?)?)(?=\s|,|$)',
    ),
  ),
  ('offset', RegExp(r'^([+\-−])(\d{2}):?(\d{2})(?=\s|,|$)')),
  ('filler', RegExp(r'^(?:(?:at|on)(?=\s|,|$)|,)')),
];

/// An ISO date-time with a bare offset, as in 2026-12-05T16:00-06:00: the
/// one form where `-06:00` cannot be the end of a range.
final _isoWithOffset = RegExp(
  r'^\d{4}-\d{1,2}-\d{1,2}t\d{1,2}:\d{2}(?::\d{2})?[+\-−]\d{2}:?\d{2}$',
);

/// Zone abbreviations people write, each used for more than one offset or
/// place, so a time with one is refused with the reason.
const _abbreviations = {
  'acdt', 'acst', 'adt', 'aedt', 'aest', 'aft', 'akdt', 'akst', 'ast', //
  'awst', 'bst', 'cat', 'cdt', 'cest', 'cet', 'chst', 'cst', 'ct', 'eat', //
  'edt', 'eest', 'eet', 'est', 'et', 'gst', 'hdt', 'hkt', 'hst', 'ict', //
  'idt', 'irst', 'ist', 'jst', 'kst', 'mdt', 'msk', 'mst', 'mt', 'ndt', //
  'npt', 'nst', 'nzdt', 'nzst', 'pdt', 'pht', 'pkt', 'pst', 'pt', 'sast', //
  'sgt', 'sst', 'wat', 'west', 'wet', 'wib', 'wit', 'wita',
};

/// Reads `/time` input in the sender's zone, which [offsetAt] gives for an
/// instant (the device's zone by default), as of [now].
TimeCommandResult resolveTimeCommand(
  String argument, {
  required DateTime now,
  Duration Function(DateTime instant)? offsetAt,
}) {
  final zoneAt = offsetAt ?? (instant) => instant.toLocal().timeZoneOffset;
  final bar = argument.indexOf('|');
  final when = (bar < 0 ? argument : argument.substring(0, bar)).trim();
  final message = bar < 0 ? null : argument.substring(bar + 1).trim();
  ({TimeCommand? command, String? error}) fail(String error) =>
      (command: null, error: error);
  ({TimeCommand? command, String? error}) done(
    DateTime instant,
    Duration offset,
  ) => (
    command: TimeCommand._(
      instant,
      offset,
      message == null || message.isEmpty ? null : message,
    ),
    error: null,
  );
  if (when.isEmpty) return fail(timeCommandHelp);

  final text = when
      .toLowerCase()
      .replaceAllMapped(
        RegExp(r'(\d{4}-\d{1,2}-\d{1,2})t(?=\d)'),
        (match) => '${match[1]} ',
      )
      .replaceAll(RegExp(r'\s+'), ' ');
  final nowSeconds = DateTime.fromMillisecondsSinceEpoch(
    now.millisecondsSinceEpoch ~/ 60000 * 60000,
    isUtc: true,
  );
  if (text == 'now') return done(nowSeconds, zoneAt(nowSeconds));
  final isoOffset = _isoWithOffset.hasMatch(when.toLowerCase());

  CalendarDate? date;
  String? dateText;
  // today, tomorrow or yesterday: their date is read once the zone is known.
  int? dayShift;
  int? weekday;
  ClockTime? clock;
  Duration? zone;
  var rest = text;
  while (rest.isNotEmpty) {
    rest = rest.trimLeft();
    if (rest.isEmpty) break;
    RegExpMatch? match;
    String? kind;
    for (final (name, pattern) in _parts) {
      match = pattern.firstMatch(rest);
      if (match != null) {
        kind = name;
        break;
      }
    }
    if (match == null || kind == null) {
      final word = RegExp(r'^[^\s,]+').stringMatch(rest) ?? rest;
      if (_abbreviations.contains(word)) {
        return fail(
          'Zone abbreviations such as “${word.toUpperCase()}” name different '
          'zones in different places. Use UTC, GMT or an offset such as '
          'UTC-06:00.',
        );
      }
      return fail('“$word” is not a date or a time. $timeCommandHelp');
    }
    final value = match;
    rest = rest.substring(value.end);
    String? setDate(CalendarDate? read, String shown) {
      if (date != null || dayShift != null) return 'Write one date.';
      if (read == null) return '$shown is not a date.';
      date = read;
      dateText = shown;
      return null;
    }

    String? setClock(int hour, int minute, int second, String? meridiem) {
      if (clock != null) return 'Write one time.';
      if (minute > 59 || second > 59) return 'That is not a time.';
      if (meridiem != null) {
        if (hour == 12 || hour == 0) {
          return '12 am and 12 pm are read both ways. Use 00:00 or noon.';
        }
        if (hour > 12) return 'That is not a time.';
        if (meridiem == 'p') hour += 12;
      } else if (hour > 23) {
        return 'Use 00:00 to 23:59. For the end of a day, use 00:00 of '
            'the next.';
      }
      clock = (hour: hour, minute: minute, second: second);
      return null;
    }

    final error = switch (kind) {
      'relative' => null,
      'weekday' => () {
        weekday =
            weekdayNames.indexWhere(
              (name) => value[1]!.startsWith(name.toLowerCase()),
            ) +
            1;
        return null;
      }(),
      'iso' => setDate(
        _date(int.parse(value[1]!), int.parse(value[2]!), int.parse(value[3]!)),
        value[0]!,
      ),
      'day' => () {
        if (date != null || dayShift != null) return 'Write one date.';
        dayShift = switch (value[1]) {
          'tomorrow' => 1,
          'yesterday' => -1,
          _ => 0,
        };
        dateText = value[1];
        return null;
      }(),
      'monthFirst' || 'dayFirst' => () {
        final monthFirst = kind == 'monthFirst';
        final month = _months[value[monthFirst ? 1 : 2]!.substring(0, 3)]!;
        final day = int.parse(value[monthFirst ? 2 : 1]!);
        final year = value[3];
        if (year == null) {
          return 'Add the year, as in ${value[0]} ${nowSeconds.add(zoneAt(nowSeconds)).year}.';
        }
        return setDate(_date(int.parse(year), month, day), value[0]!);
      }(),
      'noon' => setClock(12, 0, 0, null),
      'midnight' =>
        'Midnight is read as the start or the end of a day. Use 00:00 with '
            'the date it starts.',
      'clock' => setClock(
        int.parse(value[1]!),
        int.parse(value[2]!),
        int.parse(value[3] ?? '0'),
        value[4],
      ),
      'hour' => setClock(int.parse(value[1]!), 0, 0, value[2]),
      'zone' || 'offset' => () {
        if (zone != null) return 'Write one zone.';
        if (kind == 'offset' && !isoOffset) {
          final sign = value[1] == '+' ? '+' : '-';
          return '“${value[0]}” could be an offset or the end of a range. '
              '/time sends one time; for that offset, write '
              'UTC$sign${value[2]}:${value[3]}.';
        }
        final read = _zone(value, kind == 'offset');
        if (read == null) return 'Offsets run from UTC-12:00 to UTC+14:00.';
        zone = read;
        return null;
      }(),
      _ => null,
    };
    if (kind == 'relative') {
      if (date != null || dayShift != null || clock != null || zone != null) {
        return fail('Use “in …” on its own, like in 2 hours.');
      }
      final span = _span(value[1]!);
      if (span == null) {
        return fail(
          'Write how long from now, like in 90 minutes, in 2 hours or in 3 days.',
        );
      }
      final instant = nowSeconds.add(span);
      return done(instant, zoneAt(instant));
    }
    if (error != null) return fail(error);
  }
  if (dayShift case final shift?) {
    // Today in the sender's zone and today in a typed zone can be different
    // dates; then the word could mean either, so it is refused.
    DateTime dayIn(Duration offset) {
      final wall = nowSeconds.add(offset);
      return DateTime.utc(wall.year, wall.month, wall.day + shift);
    }

    final local = dayIn(zoneAt(nowSeconds));
    if (zone case final written? when dayIn(written) != local) {
      return fail(
        '“$dateText” is ${weekdayAndDate(local)} for you but '
        '${weekdayAndDate(dayIn(written))} in ${utcOffsetLabel(written)}. '
        'Write the date, like ${_isoDate(local)} or ${_isoDate(dayIn(written))}.',
      );
    }
    date = (year: local.year, month: local.month, day: local.day);
  }
  final day = date;
  final time = clock;
  if (day == null) {
    return fail(
      weekday != null
          ? 'A weekday alone could be this week or the next. Add the date, '
                'like 2026-12-05, or write today or tomorrow.'
          : 'Add a date: today, tomorrow, or one with its year, like '
                '2026-12-05.',
    );
  }
  if (time == null) {
    return fail('Add a time, like 16:00 or 4pm.');
  }
  if (weekday != null) {
    final actual = DateTime.utc(day.year, day.month, day.day).weekday;
    if (actual != weekday) {
      return fail('$dateText is a ${weekdayNames[actual - 1]}.');
    }
  }
  final wall = DateTime.utc(
    day.year,
    day.month,
    day.day,
    time.hour,
    time.minute,
    time.second,
  );
  if (zone case final written?) return done(wall.subtract(written), written);
  // The sender's wall clock can skip a time or show it twice when its
  // offset changes; either one is refused rather than picked.
  final candidates = <DateTime>{};
  for (final probe in [
    wall.subtract(const Duration(days: 1)),
    wall,
    wall.add(const Duration(days: 1)),
  ]) {
    final offset = zoneAt(probe);
    final instant = wall.subtract(offset);
    if (zoneAt(instant) == offset) candidates.add(instant);
  }
  final shown =
      '${_two(time.hour)}:${_two(time.minute)} on ${weekdayAndDate(wall)}';
  if (candidates.isEmpty) {
    return fail(
      '$shown does not happen in your time zone: the clocks skip it.',
    );
  }
  if (candidates.length > 1) {
    final offsets = [for (final instant in candidates) zoneAt(instant)]..sort();
    return fail(
      '$shown happens twice in your time zone. Add the offset you mean: '
      '${offsets.map(utcOffsetLabel).join(' or ')}.',
    );
  }
  final instant = candidates.single;
  return done(instant, zoneAt(instant));
}

CalendarDate? _date(int year, int month, int day) {
  if (year < 1000 || year > 9999 || month < 1 || month > 12 || day < 1) {
    return null;
  }
  if (day > DateTime.utc(year, month + 1, 0).day) return null;
  return (year: year, month: month, day: day);
}

Duration? _zone(RegExpMatch match, bool bare) {
  final sign = bare ? match[1] : match[2];
  if (sign == null) return Duration.zero;
  final hours = int.parse(bare ? match[2]! : match[3]!);
  final minutes = int.parse((bare ? match[3] : match[4]) ?? '0');
  if (minutes > 59) return null;
  final value = Duration(hours: hours, minutes: minutes);
  final signed = sign == '+' ? value : -value;
  if (signed > const Duration(hours: 14) ||
      signed < const Duration(hours: -12)) {
    return null;
  }
  return signed;
}

final _joiner = RegExp(r'^(?:\s+|,|and(?=\s))*');
final _unit = RegExp(
  r'(\d+)\s*(weeks?|w|days?|d|hours?|hrs?|h|minutes?|mins?|m)(?=\s|\d|,|$)',
);

Duration? _span(String text) {
  var rest = text.trim();
  var total = Duration.zero;
  var parts = 0;
  while (rest.isNotEmpty) {
    rest = rest.replaceFirst(_joiner, '');
    if (rest.isEmpty) break;
    final match = _unit.matchAsPrefix(rest);
    if (match == null) return null;
    final count = int.parse(match[1]!);
    if (count > 100000) return null;
    total += switch (match[2]![0]) {
      'w' => Duration(days: 7 * count),
      'd' => Duration(days: count),
      'h' => Duration(hours: count),
      _ => Duration(minutes: count),
    };
    parts++;
    rest = rest.substring(match.end);
  }
  if (parts == 0 ||
      total <= Duration.zero ||
      total > const Duration(days: 3660)) {
    return null;
  }
  return total;
}

String _two(int value) => value.toString().padLeft(2, '0');

String _isoDate(DateTime date) =>
    '${date.year.toString().padLeft(4, '0')}-${_two(date.month)}-'
    '${_two(date.day)}';
