import 'package:bloat/core/time_mentions.dart';
import 'package:flutter_test/flutter_test.dart';

String _two(int value) => value.toString().padLeft(2, '0');
String _clock(ClockTime t) =>
    '${_two(t.hour)}:${_two(t.minute)}${t.second == 0 ? '' : ':${_two(t.second)}'}';

Duration Function(DateTime) _fixed(int hours, [int minutes = 0]) =>
    (_) => Duration(hours: hours, minutes: minutes);

/// A northern zone at -6 h in winter and -5 h in summer.
Duration _central(DateTime instant) => instant.month >= 4 && instant.month <= 10
    ? const Duration(hours: -5)
    : const Duration(hours: -6);

void main() {
  group('statedTimes', () {
    StatedTime one(String text) {
      final found = statedTimes(text);
      expect(found, hasLength(1), reason: text);
      return found.single;
    }

    test('reads times with UTC, GMT, Z or a UTC offset', () {
      for (final (text, written, hour, minute, offset) in [
        ('meet at 16:00 UTC', '16:00 UTC', 16, 0, Duration.zero),
        ('16:00 utc today', '16:00 utc', 16, 0, Duration.zero),
        ('at 16:00Z.', '16:00Z', 16, 0, Duration.zero),
        ('4pm UTC', '4pm UTC', 16, 0, Duration.zero),
        ('at 4:30 p.m. GMT', '4:30 p.m. GMT', 16, 30, Duration.zero),
        ('9 am UTC', '9 am UTC', 9, 0, Duration.zero),
        ('16:00 UTC+2', '16:00 UTC+2', 16, 0, const Duration(hours: 2)),
        (
          '(16:00 UTC-05:30)',
          '16:00 UTC-05:30',
          16,
          0,
          const Duration(hours: -5, minutes: -30),
        ),
        (
          '16:00 GMT+0545',
          '16:00 GMT+0545',
          16,
          0,
          const Duration(hours: 5, minutes: 45),
        ),
        (
          '16:00 UTC−06:00',
          '16:00 UTC−06:00',
          16,
          0,
          const Duration(hours: -6),
        ),
        ('12:16:30 UTC', '12:16:30 UTC', 12, 16, Duration.zero),
      ]) {
        final time = one(text);
        expect(text.substring(time.start, time.end), written, reason: text);
        expect(time.from.hour, hour, reason: text);
        expect(time.from.minute, minute, reason: text);
        expect(time.offset, offset, reason: text);
        expect(time.date, isNull, reason: text);
      }
    });

    test('reads written dates with their date-time and zone', () {
      for (final (text, written, instant) in [
        (
          'Fri 2026-12-04 16:00 UTC-06:00',
          '2026-12-04 16:00 UTC-06:00',
          DateTime.utc(2026, 12, 4, 22),
        ),
        (
          '2026-12-05T16:00Z',
          '2026-12-05T16:00Z',
          DateTime.utc(2026, 12, 5, 16),
        ),
        (
          'at 2026-12-05T10:00-11:00',
          '2026-12-05T10:00-11:00',
          DateTime.utc(2026, 12, 5, 21),
        ),
        (
          '2026-12-05T16:00:00.250+0200',
          '2026-12-05T16:00:00.250+0200',
          DateTime.utc(2026, 12, 5, 14),
        ),
      ]) {
        final time = one(text);
        expect(text.substring(time.start, time.end), written, reason: text);
        expect(time.instant, instant, reason: text);
      }
    });

    test('reads ranges that share a zone', () {
      final dashed = one('16:00-18:00 UTC');
      expect(dashed.from.hour, 16);
      expect(dashed.until?.hour, 18);
      final spaced = one('from 16:00 – 18:00 UTC');
      expect(spaced.until?.hour, 18);
      final words = one('22:00 to 02:00 UTC');
      expect(words.until?.hour, 2);
      final shared = one('4-6pm UTC');
      expect(shared.from.hour, 16);
      expect(shared.until?.hour, 18);
      final dated = one('2026-12-05 16:00-18:00 UTC');
      expect(dated.untilInstant, DateTime.utc(2026, 12, 5, 18));
    });

    test('skips anything that does not read one way only', () {
      for (final text in [
        '16:00',
        'at 16:00 CST',
        'at 16:00 IST',
        'at 16:00 EST',
        '12pm UTC',
        '12 am UTC',
        '16 UTC',
        'Python 3 UTC',
        'in 2024 UTC',
        '16:00 UTC+20',
        '16:00+02:00',
        '16:00 -05:00',
        // A bare offset only counts in an ISO date-time; otherwise it could
        // be the end of a range.
        '2026-12-05 10:00-11:00',
        '2026-12-05 16:00 +02:00',
        '2026-12-05T16:00 -06:00',
        '2026-12-05T10:00-11:00+02:00',
        '11-1pm UTC',
        '4pmZ',
        '16:00Zulu',
        '24:00 UTC',
        '16:60 UTC',
        '2026-13-05 16:00Z',
        '2026-02-30T10:00Z',
        '2026-12-05 4pm UTC',
        'v1.16:00 UTC',
        'path/16:00Z',
        'no digits here UTC',
      ]) {
        expect(statedTimes(text), isEmpty, reason: text);
      }
    });

    test('never converts part of a candidate it skipped', () {
      expect(statedTimes('11-1pm UTC'), isEmpty);
      expect(statedTimes('2026-13-05 16:00 UTC'), isEmpty);
    });

    test('finds several times and stops at the limit', () {
      final text = List.filled(20, '10:00 UTC').join(', ');
      expect(statedTimes(text), hasLength(16));
      expect(statedTimes('9:00 UTC or 18:00 UTC+1'), hasLength(2));
    });
  });

  group('statedTimeAttribute', () {
    test('accepts a date, a time and a zone', () {
      expect(
        statedTimeAttribute('2021-04-30T09:00-0200')?.instant,
        DateTime.utc(2021, 4, 30, 11),
      );
      expect(
        statedTimeAttribute('2026-12-05T16:00Z')?.instant,
        DateTime.utc(2026, 12, 5, 16),
      );
      expect(
        statedTimeAttribute(' 2026-12-05 16:00:30.5+02:00 ')?.instant,
        DateTime.utc(2026, 12, 5, 14, 0, 30),
      );
    });

    test('rejects values that are not one instant', () {
      for (final value in [
        '2026-12-05',
        '16:00',
        '16:00Z',
        '2026-12-05T16:00',
        'P2D',
        '2026-12-05T16:00+15:00',
        '2026-02-30T16:00Z',
        'tomorrow',
      ]) {
        expect(statedTimeAttribute(value), isNull, reason: value);
      }
    });
  });

  group('describeStatedTime', () {
    TimeDescription describe(
      String text,
      Duration Function(DateTime) zone, {
      DateTime? now,
    }) => describeStatedTime(
      statedTimes(text).single,
      clock: _clock,
      now: now ?? DateTime.utc(2026, 12, 4, 12),
      offsetAt: zone,
    );

    test('converts a time without a date to the reader zone', () {
      final central = describe('16:00 UTC', _fixed(-6));
      expect(central.note, '10:00 your time');
      expect(central.details, '16:00 UTC\nYour zone: UTC-06:00');

      final sydney = describe('16:00 UTC', _fixed(11));
      expect(sydney.note, '03:00 next day, your time');

      final written = describe('20:00 UTC-06:00', _fixed(0));
      expect(written.note, '02:00 next day, your time');
      expect(written.details.split('\n').first, '02:00 next day UTC');

      final kathmandu = describe('16:00 UTC', _fixed(5, 45));
      expect(kathmandu.note, '21:45 your time');
      expect(
        describe('01:00 UTC+2', _fixed(-10)).note,
        '13:00 previous day, your time',
      );
    });

    test('names the other offset when the reader zone changes clocks', () {
      final winter = describe('16:00 UTC', _central);
      expect(winter.note, '10:00 your time');
      expect(
        winter.details,
        '16:00 UTC\nYour zone: UTC-06:00\n'
        'No date is given, so this uses your current offset. '
        'At UTC-05:00 it is 11:00.',
      );
      final summer = describe(
        '16:00 UTC',
        _central,
        now: DateTime.utc(2026, 7, 1),
      );
      expect(summer.note, '11:00 your time');
      expect(summer.details, endsWith('At UTC-06:00 it is 10:00.'));
    });

    test('converts ranges, saying a shared day shift once', () {
      expect(
        describe('16:00-18:00 UTC', _fixed(-6)).note,
        '10:00–12:00 your time',
      );
      expect(
        describe('22:00 to 02:00 UTC', _fixed(2)).note,
        '00:00–04:00 next day, your time',
      );
      expect(
        describe('20:00-23:00 UTC', _fixed(2)).note,
        '22:00–01:00 next day, your time',
      );
      expect(
        describe('16:00-18:00 UTC', _fixed(-6)).details.split('\n').first,
        '16:00–18:00 UTC',
      );
    });

    test('converts a written date, giving the date only when it changes', () {
      final same = describe('2026-12-05T16:00Z', _fixed(-6));
      expect(same.note, '10:00 your time');
      expect(same.details, 'Sat 2026-12-05 16:00 UTC\nYour zone: UTC-06:00');

      final later = describe('2026-12-05T20:00Z', _fixed(11));
      expect(later.note, 'Sun 2026-12-06 07:00 your time');

      // A dated time uses the offset at that instant, not today's.
      final july = describe('2027-07-01 16:00 UTC', _central);
      expect(july.note, '11:00 your time');
      expect(july.details, isNot(contains('No date')));
    });

    test('formats offsets', () {
      expect(utcOffsetLabel(Duration.zero), 'UTC+00:00');
      expect(utcOffsetLabel(const Duration(hours: -6)), 'UTC-06:00');
      expect(
        utcOffsetLabel(const Duration(hours: 5, minutes: 45)),
        'UTC+05:45',
      );
      expect(
        utcOffsetLabel(const Duration(hours: -9, minutes: -30)),
        'UTC-09:30',
      );
    });
  });
}
