import 'dart:io';
import 'dart:typed_data';

import 'package:desktop_services/desktop_services.dart';
import 'package:desktop_services/src/time_zones.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

int _at(String iso) => DateTime.parse(iso).millisecondsSinceEpoch ~/ 1000;

/// A TZif file: version 1 holds only 32-bit data; later versions get a slim
/// version 1 block, the 64-bit block and [footer].
Uint8List _tzif({
  int version = 2,
  List<int> times = const [],
  List<int> indices = const [],
  List<(int, bool)> types = const [(0, false)],
  String footer = '',
  int leaps = 0,
  int dstFlag = 1,
}) {
  final out = BytesBuilder();
  void u32(int value) =>
      out.add((ByteData(4)..setUint32(0, value)).buffer.asUint8List());
  void i32(int value) =>
      out.add((ByteData(4)..setInt32(0, value)).buffer.asUint8List());
  void i64(int value) =>
      out.add((ByteData(8)..setInt64(0, value)).buffer.asUint8List());
  void header(int marker, int times, int types, int characters, int leaps) {
    out.add('TZif'.codeUnits);
    out.addByte(marker);
    out.add(List.filled(15, 0));
    for (final count in [0, 0, leaps, times, types, characters]) {
      u32(count);
    }
  }

  void block(int size, List<int> times, List<int> indices, int leaps) {
    for (final time in times) {
      size == 4 ? i32(time) : i64(time);
    }
    out.add(indices);
    for (final (offset, daylight) in types) {
      i32(offset);
      out.add([if (daylight) dstFlag else 0, 0]);
    }
    out.addByte(0);
    out.add(List.filled(leaps * (size + 4), 0));
  }

  if (version == 1) {
    header(0, times.length, types.length, 1, leaps);
    block(4, times, indices, leaps);
  } else {
    header(0x30 + version, 0, types.length, 1, 0);
    block(4, const [], const [], 0);
    header(0x30 + version, times.length, types.length, 1, leaps);
    block(8, times, indices, leaps);
    out.add('\n$footer\n'.codeUnits);
  }
  return out.toBytes();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('zone names are IANA-shaped and cannot leave the zone directory', () {
    for (final name in [
      'America/Chicago',
      'America/Argentina/Buenos_Aires',
      'America/Port-au-Prince',
      'Etc/GMT+5',
      'UTC',
      'A' * 64,
    ]) {
      expect(isTimeZoneName(name), isTrue, reason: name);
      expect(DesktopTimeZones.isZoneName(name), isTrue, reason: name);
    }
    for (final name in [
      '',
      '/America/Chicago',
      'America//Chicago',
      'America/Chicago/',
      '../etc/passwd',
      'America/./Chicago',
      'America/Chi cago',
      'America/Chicago\n',
      'Europe/Zürich',
      'A' * 65,
    ]) {
      expect(isTimeZoneName(name), isFalse, reason: name);
    }
  });

  group('POSIX TZ footers', () {
    int offset(String rule, String iso) =>
        PosixTimeZoneRule.parse(rule)!.offsetSeconds(_at(iso));

    test('North American rules change at 02:00 local time', () {
      const chicago = 'CST6CDT,M3.2.0,M11.1.0';
      expect(offset(chicago, '2026-01-15T12:00:00Z'), -6 * 3600);
      expect(offset(chicago, '2026-07-01T12:00:00Z'), -5 * 3600);
      expect(offset(chicago, '2026-03-08T07:59:59Z'), -6 * 3600);
      expect(offset(chicago, '2026-03-08T08:00:00Z'), -5 * 3600);
      expect(offset(chicago, '2026-11-01T06:59:59Z'), -5 * 3600);
      expect(offset(chicago, '2026-11-01T07:00:00Z'), -6 * 3600);
      const eastern = 'EST5EDT,M3.2.0/2,M11.1.0/2';
      expect(offset(eastern, '2026-01-15T12:00:00Z'), -5 * 3600);
      expect(offset(eastern, '2026-07-01T12:00:00Z'), -4 * 3600);
      // Without a rule, POSIX implementations use the United States rule.
      expect(offset('EST5EDT', '2026-07-01T12:00:00Z'), -4 * 3600);
    });

    test('quoted names and fixed offsets with minutes', () {
      expect(offset('<+0545>-5:45', '2026-07-01T12:00:00Z'), 20700);
      expect(offset('<-03>3', '2026-07-01T12:00:00Z'), -3 * 3600);
      expect(offset('UTC0', '2026-07-01T12:00:00Z'), 0);
      expect(offset('<+0130>-1:30:15', '2026-07-01T12:00:00Z'), 5415);
    });

    test('southern and negative daylight time wrap the year', () {
      const dublin = 'IST-1GMT0,M10.5.0,M3.5.0/1';
      expect(offset(dublin, '2026-01-15T12:00:00Z'), 0);
      expect(offset(dublin, '2026-07-01T12:00:00Z'), 3600);
      expect(offset(dublin, '2026-03-29T00:59:59Z'), 0);
      expect(offset(dublin, '2026-03-29T01:00:00Z'), 3600);
      expect(offset(dublin, '2026-10-25T00:59:59Z'), 3600);
      expect(offset(dublin, '2026-10-25T01:00:00Z'), 0);
      const lordHowe = '<+1030>-10:30<+11>-11,M10.1.0,M4.1.0';
      expect(offset(lordHowe, '2026-01-15T12:00:00Z'), 11 * 3600);
      expect(offset(lordHowe, '2026-07-01T12:00:00Z'), 10 * 3600 + 1800);
    });

    test('Julian and zero-based days differ only in leap years', () {
      const julian = 'AAA0BBB,J60/0,J300/0';
      expect(offset(julian, '2024-02-29T23:59:59Z'), 0);
      expect(offset(julian, '2024-03-01T00:00:00Z'), 3600);
      expect(offset(julian, '2025-03-01T00:00:00Z'), 3600);
      const zeroBased = 'AAA0BBB,59/0,300/0';
      expect(offset(zeroBased, '2024-02-28T23:59:59Z'), 0);
      expect(offset(zeroBased, '2024-02-29T00:00:00Z'), 3600);
      expect(offset(zeroBased, '2025-02-28T23:59:59Z'), 0);
      expect(offset(zeroBased, '2025-03-01T00:00:00Z'), 3600);
    });

    test('transition times may fall outside their day', () {
      const shifted = 'AAA0BBB,M3.5.0/-1,M10.5.0/25';
      // 23:00 the day before the last Sunday of March 2026.
      expect(offset(shifted, '2026-03-28T22:59:59Z'), 0);
      expect(offset(shifted, '2026-03-28T23:00:00Z'), 3600);
      // 01:00 daylight time the day after the last Sunday of October.
      expect(offset(shifted, '2026-10-25T23:59:59Z'), 3600);
      expect(offset(shifted, '2026-10-26T00:00:00Z'), 0);
      const extended = 'AAA0BBB,M3.2.0/167,M11.1.0';
      expect(offset(extended, '2026-03-14T22:59:59Z'), 0);
      expect(offset(extended, '2026-03-14T23:00:00Z'), 3600);
      // Daylight time all year: each end meets the next start.
      const always = 'EST5EDT,0/0,J365/25';
      for (final iso in [
        '2026-01-01T05:00:00Z',
        '2026-07-01T12:00:00Z',
        '2026-12-31T23:00:00Z',
        '2027-01-01T05:00:00Z',
      ]) {
        expect(offset(always, iso), -4 * 3600, reason: iso);
      }
    });

    test('malformed rules are rejected', () {
      for (final rule in [
        '',
        'AB5',
        'CST',
        'CST25',
        '<+05',
        '<+5>-5',
        'CST6CDT,M13.1.0,M11.1.0',
        'CST6CDT,M3.6.0,M11.1.0',
        'CST6CDT,M3.2.7,M11.1.0',
        'CST6CDT,M0.2.0,M11.1.0',
        'CST6CDT,J0,J365',
        'CST6CDT,366,1',
        'CST6CDT,M3.2.0/168,M11.1.0',
        'CST6CDT,M3.2.0',
        'CST6CDT,M3.2.0,M11.1.0x',
        'CST6:60',
      ]) {
        expect(PosixTimeZoneRule.parse(rule), isNull, reason: rule);
      }
    });
  });

  group('TZif files', () {
    test('a version 1 file keeps its last type after the transitions', () {
      final zone = TzifZone.parse(
        _tzif(
          version: 1,
          times: [_at('2026-03-08T08:00:00Z'), _at('2026-11-01T07:00:00Z')],
          indices: [1, 0],
          types: [(-21600, false), (-18000, true)],
        ),
      )!;
      int offset(String iso) => zone.offsetSeconds(_at(iso));
      expect(offset('2026-01-01T00:00:00Z'), -21600);
      expect(offset('2026-03-08T08:00:00Z'), -18000);
      expect(offset('2026-12-01T00:00:00Z'), -21600);
      expect(offset('2090-07-01T00:00:00Z'), -21600);
      expect(zone.offsetAt(DateTime.utc(2026, 7)), const Duration(hours: -5));
    });

    test('a slim file uses its footer for every instant', () {
      final zone = TzifZone.parse(
        _tzif(types: [(-21600, false)], footer: 'CST6CDT,M3.2.0,M11.1.0'),
      )!;
      expect(zone.offsetSeconds(_at('1990-07-01T00:00:00Z')), -18000);
      expect(zone.offsetSeconds(_at('2090-12-01T00:00:00Z')), -21600);
    });

    test(
      'the footer applies after the last transition, type 0 before the first',
      () {
        final zone = TzifZone.parse(
          _tzif(
            version: 3,
            times: [_at('2000-01-01T00:00:00Z')],
            indices: [1],
            types: [(-20000, false), (-21600, false)],
            footer: 'CST6CDT,M3.2.0,M11.1.0',
          ),
        )!;
        expect(zone.offsetSeconds(_at('1999-12-31T23:59:59Z')), -20000);
        expect(zone.offsetSeconds(_at('2000-01-01T00:00:00Z')), -21600);
        expect(zone.offsetSeconds(_at('2026-07-01T00:00:00Z')), -18000);
      },
    );

    test('malformed files are unknown zones', () {
      final valid = _tzif(types: [(3600, false)], footer: '<+01>-1');
      expect(TzifZone.parse(valid), isNotNull);
      final candidates = <String, Uint8List>{
        'magic': Uint8List.fromList([...'TZiF'.codeUnits, ...valid.skip(4)]),
        'version': Uint8List.fromList([...valid]..[4] = 0x31),
        'truncated': valid.sublist(0, valid.length - 12),
        'no footer newline': valid.sublist(0, valid.length - 1),
        'bad footer': _tzif(footer: 'CST6CDT,M13.1.0,M11.1.0'),
        'descending': _tzif(
          times: [20, 10],
          indices: [0, 0],
          types: [(0, false)],
        ),
        'type index': _tzif(times: [10], indices: [1], types: [(0, false)]),
        'offset range': _tzif(types: [(-90000, false)]),
        'daylight flag': _tzif(types: [(0, true)], dstFlag: 2),
        'leap seconds': _tzif(version: 1, leaps: 1),
        'oversized': Uint8List.fromList([
          ...valid,
          ...List.filled(TzifZone.maxBytes, 0),
        ]),
        'empty': Uint8List(0),
      };
      for (final MapEntry(:key, :value) in candidates.entries) {
        expect(TzifZone.parse(value), isNull, reason: key);
      }
    });
  });

  group('the system zone directory', () {
    final system = Directory('/usr/share/zoneinfo').existsSync();

    test('real zones, including footer-only instants', () async {
      final zones = LinuxTimeZones(
        root: '/usr/share/zoneinfo',
        environment: const {},
      );
      Future<int?> offset(String zone, String iso) async =>
          (await zones.zone(zone))?.offsetSeconds(_at(iso));
      expect(await offset('America/Chicago', '2026-01-15T12:00:00Z'), -21600);
      expect(await offset('America/Chicago', '2026-07-01T12:00:00Z'), -18000);
      expect(await offset('America/Chicago', '2090-07-01T12:00:00Z'), -18000);
      expect(await offset('America/Chicago', '2090-12-01T12:00:00Z'), -21600);
      expect(await offset('Asia/Kathmandu', '2026-07-01T12:00:00Z'), 20700);
      expect(
        await offset('Australia/Lord_Howe', '2026-01-15T12:00:00Z'),
        39600,
      );
      expect(
        await offset('Australia/Lord_Howe', '2026-07-01T12:00:00Z'),
        37800,
      );
      expect(await offset('Europe/Dublin', '2026-01-15T12:00:00Z'), 0);
      expect(await offset('Europe/Dublin', '2026-07-01T12:00:00Z'), 3600);
      expect(await offset('Etc/GMT+5', '2026-07-01T12:00:00Z'), -18000);
      expect(await offset('UTC', '2026-07-01T12:00:00Z'), 0);
      expect(await zones.zone('Mars/Olympus'), isNull);
      expect(await zones.zone('America'), isNull);
      expect(await zones.zone('../../etc/hosts'), isNull);
    }, skip: system ? false : 'No system zone directory');
  });

  group('Linux zone lookup', () {
    late Directory temp;
    late String root;
    Uint8List fixed(int hours) => _tzif(
      types: [(hours * 3600, false)],
      footer:
          '<${hours >= 0 ? '+' : '-'}${hours.abs().toString().padLeft(2, '0')}>${-hours}',
    );
    void write(String name, Uint8List bytes) => (File(
      '$root/$name',
    )..createSync(recursive: true)).writeAsBytesSync(bytes);

    setUp(() {
      temp = Directory.systemTemp.createTempSync('desktop-time-zones');
      root = '${temp.path}/zoneinfo';
      write('Zone/A', fixed(1));
      write('Zone/B', fixed(2));
      write('Zone/C', fixed(-3));
    });
    tearDown(() => temp.deleteSync(recursive: true));

    LinuxTimeZones zones([Map<String, String> environment = const {}]) =>
        LinuxTimeZones(
          root: root,
          environment: environment,
          localtime: '${temp.path}/etc/localtime',
          timezone: '${temp.path}/etc/timezone',
        );

    test('zones resolve inside the directory only', () async {
      final lookup = zones();
      expect(
        (await lookup.zone('Zone/A'))!.offsetAt(DateTime.utc(2026)),
        const Duration(hours: 1),
      );
      Link('$root/Alias').createSync('Zone/B');
      expect(
        (await lookup.zone('Alias'))!.offsetAt(DateTime.utc(2026)),
        const Duration(hours: 2),
      );
      File('${temp.path}/outside')
        ..createSync()
        ..writeAsBytesSync(fixed(4));
      Link('$root/Escape').createSync('../outside');
      expect(await lookup.zone('Escape'), isNull);
      expect(await lookup.zone('Zone'), isNull);
      expect(await lookup.zone('Zone/Missing'), isNull);
      expect(await lookup.zone('../outside'), isNull);
      write('Zone/Large', Uint8List(TzifZone.maxBytes + 1));
      expect(await lookup.zone('Zone/Large'), isNull);
      write('Zone/Junk', Uint8List.fromList('not a zone'.codeUnits));
      expect(await lookup.zone('Zone/Junk'), isNull);
    });

    test('TZDIR is used only when it is absolute', () {
      expect(LinuxTimeZones(environment: {'TZDIR': root}).root, root);
      expect(
        LinuxTimeZones(environment: const {'TZDIR': 'zoneinfo'}).root,
        '/usr/share/zoneinfo',
      );
      expect(LinuxTimeZones(environment: const {}).root, '/usr/share/zoneinfo');
    });

    test(
      'the current zone comes from TZ, then localtime, then timezone',
      () async {
        Directory('${temp.path}/etc').createSync();
        final localtime = Link('${temp.path}/etc/localtime')
          ..createSync('$root/Zone/B');
        expect(await zones({'TZ': ':Zone/A'}).current(), 'Zone/A');
        expect(await zones({'TZ': 'Zone/A'}).current(), 'Zone/A');
        // A rule in TZ is what the process uses, and it names no zone.
        expect(await zones({'TZ': 'CST6CDT'}).current(), isNull);
        // A zone file in TZ is named by its place, or its link's.
        expect(
          await zones({'TZ': ':${temp.path}/etc/localtime'}).current(),
          'Zone/B',
        );
        expect(await zones({'TZ': '$root/Zone/A'}).current(), 'Zone/A');
        Link('${temp.path}/other').createSync('$root/posix/Zone/C');
        expect(await zones({'TZ': ':${temp.path}/other'}).current(), 'Zone/C');
        File('${temp.path}/plain').writeAsBytesSync(fixed(1));
        expect(await zones({'TZ': ':${temp.path}/plain'}).current(), isNull);
        expect(await zones().current(), 'Zone/B');
        expect(await zones({'TZ': ''}).current(), 'Zone/B');

        localtime
          ..deleteSync()
          ..createSync('/usr/share/zoneinfo/posix/Zone/C');
        expect(await zones().current(), 'Zone/C');

        localtime.deleteSync();
        File('${temp.path}/etc/localtime').writeAsBytesSync(fixed(1));
        final timezone = File('${temp.path}/etc/timezone')
          ..writeAsStringSync('Zone/A\nignored\n');
        expect(await zones().current(), 'Zone/A');
        timezone.writeAsStringSync('../zoneinfo/Zone/A\n');
        expect(await zones().current(), isNull);
        timezone.deleteSync();
        expect(await zones().current(), isNull);
      },
    );

    test('parsed zones are cached with a bound', () async {
      final lookup = zones();
      expect(
        (await lookup.zone('Zone/A'))!.offsetAt(DateTime.utc(2026)),
        const Duration(hours: 1),
      );
      write('Zone/A', fixed(5));
      expect(
        (await lookup.zone('Zone/A'))!.offsetAt(DateTime.utc(2026)),
        const Duration(hours: 1),
      );
      for (var i = 0; i < LinuxTimeZones.cacheSize; i++) {
        await lookup.zone('Missing/N$i');
      }
      expect(
        (await lookup.zone('Zone/A'))!.offsetAt(DateTime.utc(2026)),
        const Duration(hours: 5),
      );
    });
  }, skip: Platform.isWindows ? 'Requires POSIX zone paths' : false);

  group('DesktopTimeZones', () {
    const desktop = DesktopServices();
    const channel = MethodChannel('dev.slopbot.desktop_services/methods');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final calls = <MethodCall>[];
    Object? reply;
    setUp(() {
      calls.clear();
      reply = null;
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return reply;
      });
    });
    tearDown(() {
      messenger.setMockMethodCallHandler(channel, null);
      debugDefaultTargetPlatformOverride = null;
    });
    Matcher failure(DesktopErrorCode code) =>
        throwsA(isA<DesktopException>().having((e) => e.code, 'code', code));

    test('macOS asks Foundation and checks its answers', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      expect(desktop.timeZones.supported, isTrue);
      reply = 'America/Chicago';
      expect(await desktop.timeZones.current(), 'America/Chicago');
      reply = null;
      expect(await desktop.timeZones.current(), isNull);
      reply = 'GMT+05:00';
      await expectLater(
        desktop.timeZones.current(),
        failure(DesktopErrorCode.failed),
      );

      final instant = DateTime.utc(2026, 1, 15, 12);
      reply = -21600;
      expect(
        await desktop.timeZones.offsetAt('America/Chicago', instant),
        const Duration(hours: -6),
      );
      expect(calls.last.method, 'timeZones.offset');
      expect(calls.last.arguments, {
        'zone': 'America/Chicago',
        'millis': instant.millisecondsSinceEpoch,
      });
      reply = null;
      expect(await desktop.timeZones.offsetAt('Mars/Olympus', instant), isNull);
      reply = 26 * 3600;
      await expectLater(
        desktop.timeZones.offsetAt('America/Chicago', instant),
        failure(DesktopErrorCode.failed),
      );
      final sent = calls.length;
      await expectLater(
        desktop.timeZones.offsetAt('../etc/passwd', instant),
        failure(DesktopErrorCode.invalidInput),
      );
      expect(calls, hasLength(sent));
    });

    test(
      'Linux reads the zone directory without the channel',
      () async {
        debugDefaultTargetPlatformOverride = TargetPlatform.linux;
        expect(desktop.timeZones.supported, isTrue);
        expect(
          await desktop.timeZones.offsetAt(
            'America/Chicago',
            DateTime.utc(2026, 1, 15, 12),
          ),
          const Duration(hours: -6),
        );
        final current = await desktop.timeZones.current();
        expect(current == null || DesktopTimeZones.isZoneName(current), isTrue);
        await expectLater(
          desktop.timeZones.offsetAt('', DateTime.utc(2026)),
          failure(DesktopErrorCode.invalidInput),
        );
        expect(calls, isEmpty);
      },
      skip: Directory('/usr/share/zoneinfo').existsSync()
          ? false
          : 'No system zone directory',
    );

    test('other platforms reject time zones explicitly', () async {
      for (final platform in [
        TargetPlatform.windows,
        TargetPlatform.android,
        TargetPlatform.iOS,
        TargetPlatform.fuchsia,
      ]) {
        debugDefaultTargetPlatformOverride = platform;
        expect(desktop.timeZones.supported, isFalse, reason: '$platform');
        await expectLater(
          desktop.timeZones.current(),
          failure(DesktopErrorCode.unsupported),
        );
        await expectLater(
          desktop.timeZones.offsetAt('America/Chicago', DateTime.utc(2026)),
          failure(DesktopErrorCode.unsupported),
        );
      }
      expect(calls, isEmpty);
    });
  });
}
