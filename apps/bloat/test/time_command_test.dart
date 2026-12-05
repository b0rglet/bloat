import 'package:bloat/core/time_command.dart';
import 'package:flutter_test/flutter_test.dart';

/// A zone at -6 h from November to March and -5 h from April to October,
/// changing at 00:00 UTC on April 1 and November 1.
Duration _central(DateTime instant) =>
    instant.isUtc && instant.month >= 4 && instant.month <= 10
    ? const Duration(hours: -5)
    : const Duration(hours: -6);

/// Friday 2026-12-04, 12:00 in [_central].
final _now = DateTime.utc(2026, 12, 4, 18, 0, 42);

TimeCommandResult _read(String input) =>
    resolveTimeCommand(input, now: _now, offsetAt: _central);

TimeCommand _command(String input) {
  final result = _read(input);
  expect(result.error, isNull, reason: input);
  return result.command!;
}

String? _error(String input) {
  final result = _read(input);
  expect(result.command, isNull, reason: input);
  return result.error;
}

void main() {
  test('sends a date, a 24-hour time and the sender offset', () {
    final today = _command('today 16:00');
    expect(today.text, 'Fri 2026-12-04 16:00 UTC-06:00');
    expect(today.utcText, 'Fri 2026-12-04 22:00 UTC');
    expect(today.attribute, '2026-12-04T16:00-06:00');
    expect(today.command, '/time 2026-12-04T16:00-06:00');
    expect(today.instant, DateTime.utc(2026, 12, 4, 22));
    expect(today.message, isNull);
  });

  test('sends the text after the bar after the time', () {
    final standup = _command('tomorrow 4pm | standup, *bring notes*');
    expect(standup.text, 'Sat 2026-12-05 16:00 UTC-06:00');
    expect(standup.message, 'standup, *bring notes*');
    expect(
      standup.command,
      '/time 2026-12-05T16:00-06:00 | standup, *bring notes*',
    );
    expect(_command('tomorrow 4pm |  ').message, isNull);
  });

  test('reads every unambiguous way of writing a date and a time', () {
    const saturday = 'Sat 2026-12-05 16:00 UTC-06:00';
    for (final input in [
      'tomorrow 16:00',
      'tomorrow at 4pm',
      '4 pm tomorrow',
      '4:00 p.m. tomorrow',
      'Tomorrow 16:00',
      '2026-12-05 16:00',
      '2026-12-05T16:00',
      '2026/12/05 16:00',
      '2026.12.05 at 16:00',
      'Dec 5 2026 16:00',
      'Dec. 5, 2026, 4pm',
      'December 5th, 2026 at 4:00pm',
      '5 Dec 2026 16:00',
      '5th of December 2026 16:00',
      'Sat 2026-12-05 16:00',
      'Saturday, December 5, 2026, 16:00',
      'on 2026-12-05 at 16:00',
      'tomorrow,16:00',
      'tomorrow, 4pm',
    ]) {
      expect(_command(input).text, saturday, reason: input);
    }
    expect(_command('noon tomorrow').text, 'Sat 2026-12-05 12:00 UTC-06:00');
    expect(_command('yesterday 9:15').text, 'Thu 2026-12-03 09:15 UTC-06:00');
    expect(
      _command('today 16:00:30').text,
      'Fri 2026-12-04 16:00:30 UTC-06:00',
    );
    expect(_command('today 16:00:30').attribute, '2026-12-04T16:00:30-06:00');
  });

  test('a typed zone is used and shown instead of the sender one', () {
    final utc = _command('tomorrow 16:00 UTC');
    expect(utc.text, 'Sat 2026-12-05 16:00 UTC+00:00');
    expect(utc.attribute, '2026-12-05T16:00+00:00');
    expect(utc.instant, DateTime.utc(2026, 12, 5, 16));
    for (final (input, text) in [
      ('2026-12-05 16:00 GMT', 'Sat 2026-12-05 16:00 UTC+00:00'),
      ('2026-12-05 16:00UTC', 'Sat 2026-12-05 16:00 UTC+00:00'),
      ('2026-12-05T16:00Z', 'Sat 2026-12-05 16:00 UTC+00:00'),
      ('2026-12-05 16:00 UTC+5:30', 'Sat 2026-12-05 16:00 UTC+05:30'),
      ('2026-12-05 16:00 UTC-3', 'Sat 2026-12-05 16:00 UTC-03:00'),
      // A bare offset is read in an ISO date-time only.
      ('2026-12-05T16:00+02:00', 'Sat 2026-12-05 16:00 UTC+02:00'),
      ('2026-12-05T16:00−0545', 'Sat 2026-12-05 16:00 UTC-05:45'),
    ]) {
      expect(_command(input).text, text, reason: input);
    }
  });

  test('today with a typed zone needs both to be the same date', () {
    // 20:00 on Friday for the sender is already Saturday in UTC.
    final evening = DateTime.utc(2026, 12, 5, 2);
    TimeCommandResult read(String input) =>
        resolveTimeCommand(input, now: evening, offsetAt: _central);
    expect(
      read('today 16:00 UTC').error,
      '“today” is Fri 2026-12-04 for you but Sat 2026-12-05 in UTC+00:00. '
      'Write the date, like 2026-12-04 or 2026-12-05.',
    );
    expect(read('tomorrow 9:00 UTC+1').error, contains('“tomorrow”'));
    expect(
      read('today 16:00 UTC-6').command?.text,
      'Fri 2026-12-04 16:00 UTC-06:00',
    );
    expect(
      read('2026-12-05 16:00 UTC').command?.text,
      'Sat 2026-12-05 16:00 UTC+00:00',
    );
    // At noon both are Friday.
    expect(_command('today 16:00 UTC').text, 'Fri 2026-12-04 16:00 UTC+00:00');
  });

  test('uses the sender offset at that date', () {
    expect(_command('2026-07-01 16:00').text, 'Wed 2026-07-01 16:00 UTC-05:00');
  });

  test('reads now and spans from now, to the minute', () {
    expect(_command('now').text, 'Fri 2026-12-04 12:00 UTC-06:00');
    expect(_command('in 2 hours').text, 'Fri 2026-12-04 14:00 UTC-06:00');
    expect(_command('in 1h30m').text, 'Fri 2026-12-04 13:30 UTC-06:00');
    expect(
      _command('in 1 hour and 30 minutes').text,
      'Fri 2026-12-04 13:30 UTC-06:00',
    );
    expect(_command('in 90 min').text, 'Fri 2026-12-04 13:30 UTC-06:00');
    expect(_command('in 3 days').text, 'Mon 2026-12-07 12:00 UTC-06:00');
    expect(_command('in 2 weeks | review').message, 'review');
  });

  test('refuses a time the sender clock skips or shows twice', () {
    expect(_error('2026-03-31 18:30'), contains('does not happen'));
    expect(
      _error('2026-10-31 18:30'),
      allOf(contains('happens twice'), contains('UTC-06:00 or UTC-05:00')),
    );
    // An offset settles it.
    expect(
      _command('2026-10-31 18:30 UTC-5').instant,
      DateTime.utc(2026, 10, 31, 23, 30),
    );
  });

  test('refuses anything that could be read more than one way', () {
    for (final (input, reason) in [
      ('', 'Write a date and a time'),
      ('16:00', 'Add a date'),
      ('fri 16:00', 'A weekday alone'),
      ('tomorrow', 'Add a time'),
      ('Dec 5 16:00', 'Add the year'),
      ('12pm tomorrow', '12 am and 12 pm'),
      ('tomorrow 12 am', '12 am and 12 pm'),
      ('midnight tomorrow', 'Midnight'),
      ('tomorrow 16:00 CST', 'Zone abbreviations such as “CST”'),
      ('tomorrow 16:00 est', 'Zone abbreviations such as “EST”'),
      ('tomorrow 16:00 UTC+15', 'Offsets run'),
      ('Fri 2026-12-05 16:00', '2026-12-05 is a Sat'),
      ('2026-02-30 16:00', 'is not a date'),
      ('tomorrow 24:00', 'Use 00:00 to 23:59'),
      ('tomorrow 16', '“16” is not a date or a time'),
      ('05/12/2026 16:00', '“05/12/2026” is not a date or a time'),
      ('today tomorrow 16:00', 'Write one date'),
      ('today 16:00 17:00', 'Write one time'),
      ('in 2 hours tomorrow', 'Write how long'),
      ('tomorrow in 2 hours', 'on its own'),
      ('in 0 minutes', 'Write how long'),
      // After a time, a bare offset could be the end of a range.
      (
        'today 10:00-11:00',
        '“-11:00” could be an offset or the end of a range',
      ),
      ('2026-12-05 16:00+02:00', 'write UTC+02:00'),
      ('2026-12-05 16:00 -0600', 'write UTC-06:00'),
      ('2026-12-05T10:00-11:00 UTC', 'could be an offset'),
      // Only zone abbreviations are named as such.
      ('next friday 4pm', '“next” is not a date or a time'),
      ('tomorrow 16:00 bst', 'Zone abbreviations such as “BST”'),
    ]) {
      expect(_error(input), contains(reason), reason: input);
    }
  });
}
