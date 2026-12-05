/// Time-zone rules from the system's TZif files (RFC 8536), for Linux, where
/// no platform API answers for other zones. Malformed data is an unknown zone.
library;

import 'dart:io';
import 'dart:typed_data';

final _zoneCharacters = RegExp(r'^[A-Za-z0-9/_+-]+$');

/// Whether [name] has the form of an IANA zone identifier such as
/// `America/Argentina/Buenos_Aires` or `Etc/GMT+5`. Such a name can only
/// address a file below the zone directory.
bool isTimeZoneName(String name) =>
    name.isNotEmpty &&
    name.length <= 64 &&
    !name.startsWith('/') &&
    _zoneCharacters.hasMatch(name) &&
    name
        .split('/')
        .every((part) => part.isNotEmpty && part != '.' && part != '..');

int _seconds(DateTime instant) {
  final millis = instant.millisecondsSinceEpoch;
  return (millis - millis % 1000) ~/ 1000;
}

/// One zone's rules from a TZif file.
final class TzifZone {
  TzifZone._(this._times, this._types, this._offsets, this._footer);

  /// Larger files are rejected; real zones are a few kilobytes.
  static const maxBytes = 256 * 1024;

  final List<int> _times;
  final List<int> _types;
  final List<int> _offsets;
  final PosixTimeZoneRule? _footer;

  /// The zone in [bytes], or null when they are not a valid TZif file. Files
  /// with leap-second records ("right/" zones) are not supported.
  static TzifZone? parse(Uint8List bytes) {
    if (bytes.length > maxBytes) return null;
    try {
      return _TzifReader(bytes).zone();
    } on FormatException {
      return null;
    } on RangeError {
      return null;
    }
  }

  /// The UT offset at [instant].
  Duration offsetAt(DateTime instant) =>
      Duration(seconds: offsetSeconds(_seconds(instant)));

  /// The UT offset in seconds at [utc], in seconds since the epoch.
  int offsetSeconds(int utc) {
    final footer = _footer;
    if (_times.isEmpty) return footer?.offsetSeconds(utc) ?? _offsets.first;
    // RFC 8536: time type 0 applies before the first transition.
    if (utc < _times.first) return _offsets.first;
    var low = 0, high = _times.length - 1;
    while (low < high) {
      final middle = (low + high + 1) >> 1;
      if (_times[middle] <= utc) {
        low = middle;
      } else {
        high = middle - 1;
      }
    }
    if (footer != null && low == _times.length - 1 && utc > _times[low]) {
      return footer.offsetSeconds(utc);
    }
    return _offsets[_types[low]];
  }
}

final class _TzifReader {
  _TzifReader(this._bytes) : _data = ByteData.sublistView(_bytes);
  final Uint8List _bytes;
  final ByteData _data;
  var _at = 0;

  TzifZone zone() {
    final first = _header();
    if (first.version == 1) return _block(first, 4, footer: false);
    _at += first.length(4);
    final second = _header();
    if (second.version != first.version) throw const FormatException();
    return _block(second, 8, footer: true);
  }

  _Header _header() {
    if (_bytes.length < _at + 44 ||
        String.fromCharCodes(_bytes, _at, _at + 4) != 'TZif') {
      throw const FormatException();
    }
    final marker = _bytes[_at + 4];
    final version = marker == 0
        ? 1
        : marker >= 0x32 && marker <= 0x39
        ? marker - 0x30
        : throw const FormatException();
    int count(int index) => _data.getUint32(_at + 20 + index * 4);
    final header = _Header(
      version,
      isUt: count(0),
      isStd: count(1),
      leaps: count(2),
      times: count(3),
      types: count(4),
      characters: count(5),
    );
    if (header.types == 0 ||
        header.characters == 0 ||
        (header.isUt != 0 && header.isUt != header.types) ||
        (header.isStd != 0 && header.isStd != header.types)) {
      throw const FormatException();
    }
    _at += 44;
    if (_bytes.length < _at + header.length(4)) throw const FormatException();
    return header;
  }

  TzifZone _block(_Header header, int size, {required bool footer}) {
    if (header.leaps != 0) throw const FormatException();
    if (_bytes.length < _at + header.length(size)) {
      throw const FormatException();
    }
    final times = [
      for (var i = 0; i < header.times; i++)
        size == 4 ? _data.getInt32(_at + i * 4) : _data.getInt64(_at + i * 8),
    ];
    for (var i = 1; i < times.length; i++) {
      if (times[i] <= times[i - 1]) throw const FormatException();
    }
    _at += header.times * size;
    final types = _bytes.sublist(_at, _at + header.times);
    if (types.any((type) => type >= header.types)) {
      throw const FormatException();
    }
    _at += header.times;
    final offsets = <int>[];
    for (var i = 0; i < header.types; i++) {
      final offset = _data.getInt32(_at);
      if (offset <= -90000 ||
          offset >= 93600 ||
          _bytes[_at + 4] > 1 ||
          _bytes[_at + 5] >= header.characters) {
        throw const FormatException();
      }
      offsets.add(offset);
      _at += 6;
    }
    _at += header.characters;
    final indicators = _bytes.sublist(_at, _at + header.isStd + header.isUt);
    if (indicators.any((value) => value > 1)) throw const FormatException();
    _at += indicators.length;
    PosixTimeZoneRule? rule;
    if (footer) {
      if (_at >= _bytes.length || _bytes[_at] != 0x0a) {
        throw const FormatException();
      }
      final end = _bytes.indexOf(0x0a, _at + 1);
      if (end < 0) throw const FormatException();
      final text = String.fromCharCodes(_bytes, _at + 1, end);
      if (text.isNotEmpty) {
        rule = PosixTimeZoneRule.parse(text) ?? (throw const FormatException());
      }
    }
    return TzifZone._(times, types, offsets, rule);
  }
}

final class _Header {
  const _Header(
    this.version, {
    required this.isUt,
    required this.isStd,
    required this.leaps,
    required this.times,
    required this.types,
    required this.characters,
  });
  final int version, isUt, isStd, leaps, times, types, characters;

  int length(int size) =>
      times * size +
      times +
      types * 6 +
      characters +
      leaps * (size + 4) +
      isStd +
      isUt;
}

/// A POSIX TZ rule with the TZif footer extensions of RFC 8536: transition
/// times from -167 to 167 hours and daylight time all year.
final class PosixTimeZoneRule {
  const PosixTimeZoneRule._(
    this._standard,
    this._daylight,
    this._start,
    this._end,
  );

  final int _standard;
  final int? _daylight;
  final _RuleDate? _start, _end;

  /// The rule in [text], or null when it is not a valid rule.
  static PosixTimeZoneRule? parse(String text) {
    try {
      return _RuleParser(text).rule();
    } on FormatException {
      return null;
    }
  }

  /// The UT offset in seconds at [utc], in seconds since the epoch.
  int offsetSeconds(int utc) {
    final daylight = _daylight, start = _start, end = _end;
    if (daylight == null || start == null || end == null) return _standard;
    final year = DateTime.fromMillisecondsSinceEpoch(
      utc * 1000,
      isUtc: true,
    ).year;
    // The latest transition at or before [utc] decides. Daylight time starts
    // at a standard local time and ends at a daylight local time; when an end
    // and the next start coincide, daylight time continues.
    int? latest;
    var inDaylight = false;
    for (var y = year - 1; y <= year + 1; y++) {
      final ends = end.localSeconds(y) - daylight;
      if (ends <= utc && (latest == null || ends >= latest)) {
        latest = ends;
        inDaylight = false;
      }
      final starts = start.localSeconds(y) - _standard;
      if (starts <= utc && (latest == null || starts >= latest)) {
        latest = starts;
        inDaylight = true;
      }
    }
    return inDaylight ? daylight : _standard;
  }
}

enum _DateForm { julian, zeroBased, month }

final class _RuleDate {
  const _RuleDate(
    this.form,
    this.day,
    this.time, {
    this.month = 0,
    this.week = 0,
  });
  final _DateForm form;
  final int day, time, month, week;

  /// This transition in [year], as local seconds since the epoch.
  int localSeconds(int year) {
    int start(DateTime date) => _seconds(date);
    final offset = switch (form) {
      _DateForm.julian =>
        start(DateTime.utc(year)) +
            (day - 1 + (_leap(year) && day >= 60 ? 1 : 0)) * 86400,
      _DateForm.zeroBased => start(DateTime.utc(year)) + day * 86400,
      _DateForm.month => start(DateTime.utc(year, month, _monthDay(year))),
    };
    return offset + time;
  }

  int _monthDay(int year) {
    final firstWeekday = DateTime.utc(year, month).weekday % 7;
    var result = 1 + (day - firstWeekday + 7) % 7 + (week - 1) * 7;
    final length = DateTime.utc(year, month + 1, 0).day;
    while (result > length) {
      result -= 7;
    }
    return result;
  }

  static bool _leap(int year) =>
      year % 4 == 0 && (year % 100 != 0 || year % 400 == 0);
}

final class _RuleParser {
  _RuleParser(this._text);
  final String _text;
  var _at = 0;

  bool get _done => _at == _text.length;

  PosixTimeZoneRule rule() {
    _name();
    final standard = -_signedTime(24);
    if (_done) return PosixTimeZoneRule._(standard, null, null, null);
    _name();
    final daylight = !_done && _text[_at] != ','
        ? -_signedTime(24)
        : standard + 3600;
    // POSIX leaves a missing rule to the implementation; glibc and tzcode use
    // the United States rule.
    var start = const _RuleDate(_DateForm.month, 0, 7200, month: 3, week: 2);
    var end = const _RuleDate(_DateForm.month, 0, 7200, month: 11, week: 1);
    if (!_done) {
      _expect(',');
      start = _date();
      _expect(',');
      end = _date();
    }
    if (!_done) throw const FormatException();
    return PosixTimeZoneRule._(standard, daylight, start, end);
  }

  void _expect(String character) {
    if (_done || _text[_at] != character) throw const FormatException();
    _at++;
  }

  void _name() {
    if (!_done && _text[_at] == '<') {
      final close = _text.indexOf('>', _at + 1);
      if (close < 0) throw const FormatException();
      final name = _text.substring(_at + 1, close);
      if (name.length < 3 || !RegExp(r'^[A-Za-z0-9+-]+$').hasMatch(name)) {
        throw const FormatException();
      }
      _at = close + 1;
      return;
    }
    final start = _at;
    while (!_done && RegExp('[A-Za-z]').hasMatch(_text[_at])) {
      _at++;
    }
    if (_at - start < 3) throw const FormatException();
  }

  int _number(int digits, int maximum) {
    final start = _at;
    while (!_done && _at - start < digits && _isDigit(_text.codeUnitAt(_at))) {
      _at++;
    }
    if (_at == start) throw const FormatException();
    final value = int.parse(_text.substring(start, _at));
    if (value > maximum) throw const FormatException();
    return value;
  }

  static bool _isDigit(int unit) => unit >= 0x30 && unit <= 0x39;

  /// `[+-]hh[:mm[:ss]]` in seconds, with hours up to [hours].
  int _signedTime(int hours) {
    var sign = 1;
    if (!_done && (_text[_at] == '+' || _text[_at] == '-')) {
      if (_text[_at] == '-') sign = -1;
      _at++;
    }
    var seconds = _number(3, hours) * 3600;
    if (!_done && _text[_at] == ':') {
      _at++;
      seconds += _number(2, 59) * 60;
      if (!_done && _text[_at] == ':') {
        _at++;
        seconds += _number(2, 59);
      }
    }
    return sign * seconds;
  }

  _RuleDate _date() {
    final _RuleDate date;
    if (!_done && _text[_at] == 'J') {
      _at++;
      final day = _number(3, 365);
      if (day < 1) throw const FormatException();
      date = _RuleDate(_DateForm.julian, day, 7200);
    } else if (!_done && _text[_at] == 'M') {
      _at++;
      final month = _number(2, 12);
      _expect('.');
      final week = _number(1, 5);
      _expect('.');
      final weekday = _number(1, 6);
      if (month < 1 || week < 1) throw const FormatException();
      date = _RuleDate(
        _DateForm.month,
        weekday,
        7200,
        month: month,
        week: week,
      );
    } else {
      date = _RuleDate(_DateForm.zeroBased, _number(3, 365), 7200);
    }
    if (_done || _text[_at] != '/') return date;
    _at++;
    return _RuleDate(
      date.form,
      date.day,
      _signedTime(167),
      month: date.month,
      week: date.week,
    );
  }
}

/// Zones in the system's TZif directory: `$TZDIR` when it is absolute,
/// otherwise `/usr/share/zoneinfo`. Names cannot leave that directory.
final class LinuxTimeZones {
  LinuxTimeZones({
    String? root,
    Map<String, String>? environment,
    this.localtime = '/etc/localtime',
    this.timezone = '/etc/timezone',
  }) : _environment = environment ?? Platform.environment,
       root = root ?? _defaultRoot(environment ?? Platform.environment);

  static String _defaultRoot(Map<String, String> environment) {
    final directory = environment['TZDIR'];
    return directory != null && directory.startsWith('/')
        ? directory
        : '/usr/share/zoneinfo';
  }

  /// Parsed zones kept in memory, least recently used first out.
  static const cacheSize = 32;

  final String root, localtime, timezone;
  final Map<String, String> _environment;
  // Map literals keep insertion order, so the first key is the oldest.
  final _cache = <String, TzifZone?>{};

  /// The rules of [name], or null when the system has no such zone.
  Future<TzifZone?> zone(String name) async {
    if (!isTimeZoneName(name)) return null;
    if (_cache.containsKey(name)) {
      return _cache[name] = _cache.remove(name);
    }
    final zone = await _load(name);
    _cache[name] = zone;
    if (_cache.length > cacheSize) _cache.remove(_cache.keys.first);
    return zone;
  }

  Future<TzifZone?> _load(String name) async {
    try {
      final base = await Directory(root).resolveSymbolicLinks();
      final path = await File('$root/$name').resolveSymbolicLinks();
      if (!path.startsWith('$base/') ||
          await FileSystemEntity.type(path, followLinks: false) !=
              FileSystemEntityType.file) {
        return null;
      }
      final file = await File(path).open();
      try {
        final bytes = await file.read(TzifZone.maxBytes + 1);
        return TzifZone.parse(bytes);
      } finally {
        await file.close();
      }
    } on FileSystemException {
      return null;
    }
  }

  /// The zone the system uses: `$TZ` when set, otherwise the target of
  /// [localtime] or the first line of [timezone]. `$TZ` can name a zone, or a
  /// zone file by its path, as in `:/etc/localtime`. Null when `$TZ` holds a
  /// rule rather than a zone, or when nothing names an existing zone.
  Future<String?> current() async {
    final variable = _environment['TZ'];
    if (variable != null && variable.isNotEmpty) {
      final value = variable.startsWith(':') ? variable.substring(1) : variable;
      if (!value.startsWith('/')) return _existing(value);
      // The system's own file is read as below, its name file included;
      // another is named by its place under zoneinfo, or its link's.
      if (value != localtime) return _fileZone(value);
    }
    if (await _fileZone(localtime) case final zone?) return zone;
    try {
      final file = await File(timezone).open();
      try {
        final text = String.fromCharCodes(await file.read(256));
        return await _existing(text.split('\n').first.trim());
      } finally {
        await file.close();
      }
    } on FileSystemException {
      return null;
    }
  }

  /// The zone a zone file is, from its path or, for a link, its target, such
  /// as `/usr/share/zoneinfo/Europe/Berlin`.
  Future<String?> _fileZone(String path) async {
    String? target;
    try {
      target = await Link(path).target();
    } on FileSystemException {
      // Not a link.
    }
    for (final place in [path, ?target]) {
      final index = place.lastIndexOf('zoneinfo/');
      if (index < 0) continue;
      var name = place.substring(index + 'zoneinfo/'.length);
      for (final variant in const ['posix/', 'right/']) {
        if (name.startsWith(variant)) name = name.substring(variant.length);
      }
      if (await _existing(name) case final zone?) return zone;
    }
    return null;
  }

  Future<String?> _existing(String name) async =>
      isTimeZoneName(name) && await zone(name) != null ? name : null;
}
