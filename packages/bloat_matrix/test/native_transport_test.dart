import 'dart:async';
import 'dart:ffi';
import 'dart:isolate';

import 'package:test/test.dart';
import 'package:bloat_matrix/bloat_matrix.dart';
import 'package:bloat_matrix/transport_benchmark.dart';
import 'package:bloat_matrix/src/ffi/transport.dart';
import 'package:bloat_matrix/src/ffi/bindings.dart' as ffi;
import 'package:bloat_matrix/src/ffi/wire.dart';

Future<void> _busyIsolate(SendPort port) async {
  final transport = ManualTransport();
  StreamSubscription<TimelineUpdate>? sub;
  sub = transport.stream(500, 8192, 256).listen((_) {
    sub!.pause();
    port.send(true);
  });
}

void main() {
  test('loaded native library exports the expected ABI and rejects a schema mismatch', () {
    final actual = ffi.bloat_abi_version();
    expect(actual, nativeAbiVersion);
    validateNativeAbi(
      libraryVersion: actual,
      dartApiMajor: NativeApi.majorVersion,
    );
    expect(
      () => validateNativeAbi(
        libraryVersion: actual - 1,
        dartApiMajor: NativeApi.majorVersion,
      ),
      throwsStateError,
    );
  });
  test(
    'manual native ABI returns typed errors and ordered bounded snapshots',
    () async {
      await MatrixSdk.initialize();
      expect(await coreVersion(), contains('Matrix SDK 0.19.1'));
      await expectLater(
        ChatSession.login(
          homeserver: 'http://remote.invalid',
          username: 'probe',
          password: 'fixture',
          dataPath: 'unused',
          storeSecret: 'fixture-secret-long-enough',
        ),
        throwsA(
          isA<CoreError>().having(
            (e) => e.kind,
            'kind',
            CoreErrorKind.invalidInput,
          ),
        ),
      );
      final transport = ManualTransport();
      final snapshots = await transport.stream(50, 120, 32).toList();
      expect(snapshots.map((s) => s.sequence), List.generate(32, (i) => i));
      expect(snapshots.first.messages.first.senderName, 'User 0 🦀');
      await expectLater(
        transport.timeline(1001, 0, 0),
        throwsA(
          isA<CoreError>().having(
            (e) => e.kind,
            'kind',
            CoreErrorKind.invalidInput,
          ),
        ),
      );
    },
  );
  test(
    'pausing retains order and cancellation waits for native cleanup',
    () async {
      final transport = ManualTransport(), values = <int>[];
      final done = Completer<void>();
      late StreamSubscription<TimelineUpdate> sub;
      sub = transport.stream(50, 120, 32).listen((value) {
        values.add(value.sequence);
        if (values.length == 1) {
          sub.pause();
          Timer(const Duration(milliseconds: 50), sub.resume);
        }
      }, onDone: done.complete);
      await done.future.timeout(const Duration(seconds: 10));
      expect(values, List.generate(32, (i) => i));
      final first = Completer<void>();
      late StreamSubscription<TimelineUpdate> paused;
      paused = transport.stream(500, 120, 256).listen((_) {
        paused.pause();
        if (!first.isCompleted) first.complete();
      });
      await first.future;
      await paused.cancel().timeout(const Duration(seconds: 10));
      await transport.empty();
    },
  );
  test('disposing an owner cancels pending calls and paused streams', () async {
    // Fixture operations do not use a resource ID. Exercise owner lifetime
    // independently of account/network state, with an unregistered token.
    final owner = NativeHandle(1 << 50);
    final pending = NativeTransport.instance.call<void>(
      64,
      0,
      null,
      (r) {},
      owner: owner,
    );
    owner.dispose();
    await expectLater(
      pending,
      throwsA(
        isA<CoreError>().having((e) => e.kind, 'kind', CoreErrorKind.closed),
      ),
    );

    final streamOwner = NativeHandle((1 << 50) + 1);
    final first = Completer<void>();
    final pausedDone = Completer<void>();
    var received = 0;
    late StreamSubscription<TimelineUpdate> sub;
    sub = NativeTransport.instance
        .watch(
          63,
          0,
          WireWriter()
            ..u32(500)
            ..u32(120)
            ..u32(256),
          readTimelineUpdate,
          owner: streamOwner,
        )
        .listen(
          (_) {
            received++;
            if (!first.isCompleted) {
              sub.pause();
              first.complete();
            }
          },
          onError: pausedDone.completeError,
          onDone: pausedDone.complete,
        );
    await first.future;
    streamOwner.dispose();
    sub.resume();
    await pausedDone.future.timeout(const Duration(seconds: 10));
    expect(received, lessThan(256));
    await ManualTransport().empty();

    final closingOwner = NativeHandle((1 << 50) + 2);
    final closed = Completer<void>();
    NativeTransport.instance
        .watch(
          63,
          0,
          WireWriter()
            ..u32(50)
            ..u32(120)
            ..u32(256),
          readTimelineUpdate,
          owner: closingOwner,
        )
        .listen(
          (_) => closingOwner.dispose(),
          onError: closed.completeError,
          onDone: closed.complete,
        );
    await closed.future.timeout(const Duration(seconds: 10));
  });
  test(
    'isolate death reclaims undelivered native replies without stale callbacks',
    () async {
      final ready = ReceivePort();
      final isolate = await Isolate.spawn(_busyIsolate, ready.sendPort);
      await ready.first.timeout(const Duration(seconds: 10));
      isolate.kill(priority: Isolate.immediate);
      ready.close();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect((await ManualTransport().timeline(1, 0, 0)).messages.length, 1);
    },
  );
}
