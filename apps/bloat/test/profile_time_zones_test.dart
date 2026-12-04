import 'dart:async';

import 'package:bloat/core/profile_time_zones.dart';
import 'package:flutter_test/flutter_test.dart';

class _Backend implements ProfileTimeZoneBackend {
  final lookups = <String>[];
  final zones = <String, String?>{};
  Completer<void>? gate;
  bool fail = false;

  @override
  Future<String?> profileTimeZone(String userId) async {
    lookups.add(userId);
    await gate?.future;
    if (fail) throw StateError('offline');
    return zones[userId];
  }

  @override
  Future<void> setProfileTimeZone(String? zone) async {}
}

void main() {
  test('a shared zone is read once and kept for an hour', () async {
    var now = DateTime.utc(2026, 12, 4, 12);
    final cache = ProfileTimeZones(clock: () => now);
    final backend = _Backend()..zones['@maya:test'] = 'Asia/Tokyo';
    backend.gate = Completer<void>();
    final first = cache.lookup('@maya:test', backend);
    final second = cache.lookup('@maya:test', backend);
    backend.gate!.complete();
    expect(await first, 'Asia/Tokyo');
    expect(await second, 'Asia/Tokyo');
    expect(backend.lookups, ['@maya:test']);
    backend.gate = null;

    now = now.add(const Duration(minutes: 59));
    expect(await cache.lookup('@maya:test', backend), 'Asia/Tokyo');
    expect(backend.lookups, hasLength(1));
    backend.zones['@maya:test'] = null;
    now = now.add(const Duration(minutes: 2));
    expect(await cache.lookup('@maya:test', backend), isNull);
    expect(backend.lookups, hasLength(2));
  });

  test(
    'a failed lookup reads as no zone and is retried after five minutes',
    () async {
      var now = DateTime.utc(2026, 12, 4, 12);
      final cache = ProfileTimeZones(clock: () => now);
      final backend = _Backend()
        ..fail = true
        ..zones['@leo:test'] = 'Europe/Berlin';
      expect(await cache.lookup('@leo:test', backend), isNull);
      backend.fail = false;
      expect(await cache.lookup('@leo:test', backend), isNull);
      expect(backend.lookups, hasLength(1));
      now = now.add(const Duration(minutes: 6));
      expect(await cache.lookup('@leo:test', backend), 'Europe/Berlin');
    },
  );

  test('clearing forgets every zone read', () async {
    final cache = ProfileTimeZones();
    final backend = _Backend()..zones['@maya:test'] = 'Asia/Tokyo';
    await cache.lookup('@maya:test', backend);
    cache.clear();
    await cache.lookup('@maya:test', backend);
    expect(backend.lookups, hasLength(2));
  });

  test('it keeps at most 512 people, dropping the oldest', () async {
    final cache = ProfileTimeZones();
    final backend = _Backend();
    for (var i = 0; i <= 512; i++) {
      await cache.lookup('@user$i:test', backend);
    }
    await cache.lookup('@user512:test', backend);
    expect(backend.lookups, hasLength(513));
    await cache.lookup('@user0:test', backend);
    expect(backend.lookups, hasLength(514));
  });
}
