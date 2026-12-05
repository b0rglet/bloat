import 'dart:async';

import 'package:bloat/core/profile_time_zones.dart';
import 'package:bloat/core/time_zone_sharing.dart';
import 'package:flutter_test/flutter_test.dart';

/// A profile on a server: writes can be held back and fail.
class _Profile implements ProfileTimeZoneBackend {
  _Profile(this.userId);
  final String userId;
  String? zone;
  final writes = <String?>[];
  final reads = <String>[];
  Completer<void>? hold;
  bool fail = false;

  @override
  Future<String?> profileTimeZone(String userId) async {
    reads.add(userId);
    if (fail) throw StateError('offline');
    return userId == this.userId ? zone : null;
  }

  @override
  Future<void> setProfileTimeZone(String? zone) async {
    final gate = hold;
    if (gate != null) await gate.future;
    if (fail) throw StateError('offline');
    writes.add(zone);
    this.zone = zone;
  }

  TimeZoneAccount get account => (userId: userId, backend: this);
}

void main() {
  late DateTime now;
  late List<Map<String, String>> saved;
  late TimeZoneSharing sharing;
  setUp(() {
    now = DateTime.utc(2026, 12, 4, 12);
    saved = [];
    sharing = TimeZoneSharing(onSharesChanged: saved.add, clock: () => now);
  });
  tearDown(() => sharing.dispose());

  Future<String?> berlin() async => 'Europe/Berlin';

  test('saves the zone before writing it, and removes it when off', () async {
    final alex = _Profile('@alex:test');
    await sharing.sync(
      share: true,
      zone: berlin,
      accounts: {'a': alex.account},
    );
    expect(alex.zone, 'Europe/Berlin');
    expect(saved.single, {'a': 'Europe/Berlin'});
    expect(sharing.pendingRemovals.value, isEmpty);

    await sharing.sync(
      share: false,
      zone: berlin,
      accounts: {'a': alex.account},
    );
    expect(alex.zone, isNull);
    expect(saved.last, isEmpty);
  });

  test('a quick on and off ends with the zone removed', () async {
    final alex = _Profile('@alex:test')..hold = Completer<void>();
    final on = sharing.sync(
      share: true,
      zone: berlin,
      accounts: {'a': alex.account},
    );
    await pumpEventQueue();
    // The write is in flight when sharing is turned off.
    expect(sharing.shares, {'a': 'Europe/Berlin'});
    final off = sharing.sync(
      share: false,
      zone: berlin,
      accounts: {'a': alex.account},
    );
    alex.hold!.complete();
    await Future.wait([on, off]);
    expect(alex.writes, ['Europe/Berlin', null]);
    expect(alex.zone, isNull);
    expect(sharing.shares, isEmpty);
  });

  test('a quick off and on ends with the zone shared', () async {
    final alex = _Profile('@alex:test');
    await sharing.sync(
      share: true,
      zone: berlin,
      accounts: {'a': alex.account},
    );
    alex.hold = Completer<void>();
    final off = sharing.sync(
      share: false,
      zone: berlin,
      accounts: {'a': alex.account},
    );
    await pumpEventQueue();
    // The removal is in flight when sharing is turned on again.
    final on = sharing.sync(
      share: true,
      zone: berlin,
      accounts: {'a': alex.account},
    );
    alex.hold!.complete();
    await Future.wait([off, on]);
    expect(alex.writes, ['Europe/Berlin', null, 'Europe/Berlin']);
    expect(alex.zone, 'Europe/Berlin');
    expect(sharing.shares, {'a': 'Europe/Berlin'});
  });

  test(
    'a failed removal stays pending, is retried, and survives a restart',
    () async {
      final alex = _Profile('@alex:test');
      await sharing.sync(
        share: true,
        zone: berlin,
        accounts: {'a': alex.account},
      );
      alex.fail = true;
      await sharing.sync(
        share: false,
        zone: berlin,
        accounts: {'a': alex.account},
      );
      expect(alex.zone, 'Europe/Berlin');
      expect(sharing.pendingRemovals.value, {'a'});

      // A later run restores what was saved and removes it once it can.
      final later = TimeZoneSharing(onSharesChanged: saved.add)
        ..restore(saved.last);
      addTearDown(later.dispose);
      alex.fail = false;
      await later.sync(share: false, zone: berlin, accounts: const {});
      expect(later.pendingRemovals.value, {'a'});
      await later.sync(
        share: false,
        zone: berlin,
        accounts: {'a': alex.account},
      );
      expect(alex.zone, isNull);
      expect(later.pendingRemovals.value, isEmpty);
      expect(saved.last, isEmpty);
    },
  );

  test('a zone another client set since is left alone', () async {
    final alex = _Profile('@alex:test');
    await sharing.sync(
      share: true,
      zone: berlin,
      accounts: {'a': alex.account},
    );
    alex.zone = 'Asia/Tokyo';
    await sharing.sync(
      share: false,
      zone: berlin,
      accounts: {'a': alex.account},
    );
    expect(alex.zone, 'Asia/Tokyo');
    expect(alex.writes, ['Europe/Berlin']);
    expect(sharing.shares, isEmpty);
  });

  test('an unchanged zone is checked again after ten minutes', () async {
    final alex = _Profile('@alex:test');
    final accounts = {'a': alex.account};
    await sharing.sync(share: true, zone: berlin, accounts: accounts);
    await sharing.sync(share: true, zone: berlin, accounts: accounts);
    expect(alex.writes, hasLength(1));
    expect(alex.reads, isEmpty);

    now = now.add(const Duration(minutes: 11));
    await sharing.sync(share: true, zone: berlin, accounts: accounts);
    expect(alex.reads, ['@alex:test']);
    expect(alex.writes, hasLength(1));

    // Removed elsewhere: it is shared again.
    alex.zone = null;
    now = now.add(const Duration(minutes: 11));
    await sharing.sync(share: true, zone: berlin, accounts: accounts);
    expect(alex.zone, 'Europe/Berlin');
    expect(alex.writes, hasLength(2));
  });

  test('signing out removes the zone and forgets the account', () async {
    final alex = _Profile('@alex:test'), sam = _Profile('@sam:test');
    await sharing.sync(
      share: true,
      zone: berlin,
      accounts: {'a': alex.account, 'b': sam.account},
    );
    await sharing.release('a', alex.account);
    expect(alex.zone, isNull);
    expect(sharing.shares, {'b': 'Europe/Berlin'});

    sharing.retain({'c'});
    expect(sharing.shares, isEmpty);
    expect(saved.last, isEmpty);
  });
}
