// Headless parity/regression checks for migrated desktop acceptance mechanics.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';

import 'lib/desktop_acceptance.dart';
import 'lib/retention_diagnostics.dart';
import 'lib/retention_image.dart';
import 'lib/profile_measurement.dart';
import 'lib/retention_report.dart';
import 'native_desktop_fixture.dart';

void main() {
  test('desktop fixtures respect the selected Xcode and explicit overrides', () {
    expect(
      profileEnvironment()['DEVELOPER_DIR'],
      Platform.environment['DEVELOPER_DIR'],
    );
    const developer = '/fixture/Xcode-build.app/Contents/Developer';
    expect(
      desktopEnvironment({'DEVELOPER_DIR': developer})['DEVELOPER_DIR'],
      developer,
    );
  });

  test('profile launches select a fixture bundle and ordinary desktop builds retain the product identity', () {
    expect(profileEnvironment()[fixtureBundleSetting], profileBundle);
    expect(desktopEnvironment()[fixtureBundleSetting], isNot(profileBundle));
  });
  ProfileMeasurement measured() {
    final result = ProfileMeasurement();
    result.markers.addAll({
      'start': {'pid': 1, 'start': '2026-01-01T00:00:00Z'},
      'end': {
        'pid': 1,
        'end': '2026-01-01T00:00:10Z',
        'native_focus_loss_count': 0,
        'focus_recoveries': 0,
        'framework_errors': 0,
        'unhandled_async_errors': 0,
        'builds': {'count': 100, 'over_16667_micros': 0},
        'rasters': {'count': 100, 'over_16667_micros': 0},
      },
    });
    result.samples.addAll([
      {'time': '2026-01-01T00:00:00Z', 'rss_kib': 1024, 'cpu_seconds': 1},
      {'time': '2026-01-01T00:00:10Z', 'rss_kib': 2048, 'cpu_seconds': 2},
    ]);
    result.inspections.add({
      'foreground_matches': true,
      'desktop_available': true,
    });
    return result;
  }

  test('retention reports require frame, runtime and uninterrupted foreground gates', () {
    Map<String, dynamic> report(ProfileMeasurement value) => retentionReport(
      result: value,
      mode: 'profile',
      seconds: 10,
      media: true,
    );
    expect(report(measured())['passed'], true);
    final frame = measured();
    frame.markers['end'] = {
      ...object(frame.markers['end']),
      'builds': {'count': 100, 'over_16667_micros': 2},
    };
    expect(report(frame)['passed'], false);
    final error = measured();
    error.markers['end'] = {
      ...object(error.markers['end']),
      'unhandled_async_errors': 1,
    };
    expect(report(error)['passed'], false);
    final focus = measured();
    focus.inspections[0]['recovery_attempted'] = true;
    expect(report(focus)['passed'], false);
  });
  test('growing retention reports verify painted counts and required outage audits', () {
    final result = measured();
    result.markers['growth'] = {
      'texts_painted': 3,
      'thread_replies_painted': 2,
      'outage_queue_roundtrips': 0,
      'exact_search_targets_painted': 1,
    };
    const counts = {'text': 3, 'thread': 2, 'queue_audits': 0};
    expect(
      retentionReport(
        result: result,
        mode: 'release',
        seconds: 10,
        media: false,
        counts: counts,
      )['passed'],
      true,
    );
    expect(
      retentionReport(
        result: result,
        mode: 'release',
        seconds: 600,
        media: false,
        counts: counts,
      )['passed'],
      false,
    );
    result.markers['growth'] = {
      ...object(result.markers['growth']),
      'texts_painted': 2,
    };
    expect(
      retentionReport(
        result: result,
        mode: 'release',
        seconds: 10,
        media: false,
        counts: counts,
      )['passed'],
      false,
    );
  });
  test(
    'resource sampling and CPU summaries preserve accumulated-time semantics',
    () {
      final a = parseResourceSample(
        '1024 0.4 1:02.50',
        91,
        DateTime.utc(2026, 1, 1),
      )!;
      final b = parseResourceSample(
        '3072 99.0 1:04.50',
        91,
        DateTime.utc(2026, 1, 1, 0, 0, 10),
      )!;
      expect(a['cpu_seconds'], 62.5);
      expect(a['pid'], 91);
      final summary = resourceSummary(
        [Map<String, dynamic>.from(a), Map<String, dynamic>.from(b)],
        retention: true,
        seconds: 600,
      );
      expect(summary['cpu_percent_from_accumulated_time'], 20);
      expect(summary['rss_peak_mib'], 3);
      expect(summary['rss_first_5min_mean_mib'], 2);
      expect(parseResourceSample('', 91, DateTime.utc(2026)), isNull);
    },
  );
  test(
    'allocation diagnostics aggregate bytes without inspecting object contents',
    () {
      final before = parseAllocationCapture(
        '0x01: MALLOC_TINY (24 bytes)\n0x02: MALLOC_SMALL (128 bytes)\nnot an allocation',
      );
      final after = parseAllocationCapture(
        '0x02: MALLOC_SMALL (128 bytes)\n0x03: MALLOC_TINY (64 bytes)',
      );
      expect(before.length, 2);
      expect(classGrowth(before, after).first, {
        'allocator_class': 'MALLOC_TINY',
        'bytes_before': 24,
        'bytes_after': 64,
        'bytes_delta': 40,
      });
    },
  );
  test(
    'synthetic retention image is deterministic RGBA with valid PNG chunks',
    () {
      final a = retentionImage(), b = retentionImage();
      expect(a, b);
      expect(a.length, greaterThan(2000000));
      expect(a.take(8), [137, 80, 78, 71, 13, 10, 26, 10]);
      final data = ByteData.sublistView(a);
      var cursor = 8;
      final compressed = BytesBuilder();
      while (cursor < a.length) {
        final length = data.getUint32(cursor);
        final kind = ascii.decode(a.sublist(cursor + 4, cursor + 8));
        final content = a.sublist(cursor + 4, cursor + 8 + length);
        expect(pngCrc32(content), data.getUint32(cursor + 8 + length));
        if (kind == 'IHDR') {
          expect(data.getUint32(cursor + 8), 768);
          expect(data.getUint32(cursor + 12), 768);
        }
        if (kind == 'IDAT') {
          compressed.add(a.sublist(cursor + 8, cursor + 8 + length));
        }
        cursor += length + 12;
      }
      final rows = ZLibDecoder().convert(compressed.takeBytes());
      expect(rows.length, 768 * (1 + 768 * 4));
      for (var index = 0; index < 768; index++) {
        expect(rows[index * (1 + 768 * 4)], 0);
      }
      expect(pngCrc32(ascii.encode('123456789')), 0xcbf43926);
    },
  );
  test('command drains immediate stdout and stderr and hides secret arguments on failure', () async {
    final result = await command([Platform.resolvedExecutable, '--version']);
    expect(result.exitCode, 0);
    expect('${result.stdout}${result.stderr}', contains('Dart SDK'));
    try {
      await command(['/bin/sh', '-c', 'exit 9', 'disposable-secret-canary']);
      fail('Expected failure');
    } catch (error) {
      expect(error.toString(), isNot(contains('disposable-secret-canary')));
    }
  });
  test(
    'VM diagnostic refuses non-loopback service before any connection',
    () async {
      await withTemporaryDirectory('bloat-vm-diagnostic-test-', (root) async {
        final log = File('$root/log');
        log.writeAsStringSync(
          'A Dart VM Service on macOS is available at: http://example.invalid/secret/\nBLOAT_RETENTION_START {"pid":42}\n',
        );
        await expectLater(
          VmDiagnostic.wait(log.path, timeout: const Duration(seconds: 1)),
          throwsA(anything),
        );
      });
    },
  );
  test('VM diagnostic validates owned PID and rejects redirects', () async {
    final listener = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    var redirectHits = 0;
    final subscription = listener.listen((request) {
      if (request.uri.path == '/getVM') {
        request.response.write(
          jsonEncode({
            'result': {
              'pid': 42,
              'isolates': [
                {'id': 'isolate/1', 'name': 'main'},
              ],
            },
          }),
        );
      } else {
        redirectHits++;
        request.response.statusCode = 302;
        request.response.headers.set('location', 'http://example.invalid/');
      }
      request.response.close();
    });
    try {
      final vm = VmDiagnostic(Uri.parse('http://127.0.0.1:${listener.port}'), {
        'pid': 42,
      });
      expect(await vm.mainIsolate(), 'isolate/1');
      await expectLater(
        VmDiagnostic(vm.uri, {'pid': 7}).mainIsolate(),
        throwsA(anything),
      );
      await expectLater(vm.rpc('redirect'), throwsA(anything));
      expect(redirectHits, 1);
    } finally {
      await subscription.cancel();
      await listener.close(force: true);
    }
  });
  test('native reply transport multiplexes replies and settles pending calls on exit', () async {
    await withTemporaryDirectory('bloat-native-protocol-test-', (root) async {
      final child = File('$root/child.dart')
        ..writeAsStringSync(
          '''import 'dart:convert';import 'dart:io';Future<void> main()async{stdout.writeln('{"ready":true}');await for(final line in stdin.transform(utf8.decoder).transform(const LineSplitter())){final call=jsonDecode(line) as Map;final method=call['method'];if(method=='pending')continue;if(method=='host.quit'){stdout.writeln(jsonEncode({'id':call['id'],'value':null}));return;}stdout.writeln(jsonEncode({'id':call['id'],'value':method=='notifications.clearAll'?null:call['arguments']}));}}''',
        );
      final process = await Process.start(Platform.resolvedExecutable, [
        child.path,
      ]);
      final host = NativeHost.attachProcess(process);
      await host.ready.timeout(const Duration(seconds: 5));
      final a = host.begin('one', arguments: {'number': 1}),
          b = host.begin('two', arguments: {'number': 2});
      expect((await a.future)['value'], {'number': 1});
      expect((await b.future)['value'], {'number': 2});
      final pending = host.begin('pending');
      await host.close();
      expect((await pending.future)['error'], 'processExited');
    });
  });
  test(
    'owned session cancellation terminates its complete subprocess group',
    () async {
      if (Platform.isWindows) return;
      await withTemporaryDirectory('bloat-owned-group-test-', (root) async {
        final child = File('$root/child.dart')
          ..writeAsStringSync(
            '''import 'dart:io';Future<void> main()async{final child=await Process.start('/bin/sleep',['30']);stdout.writeln(child.pid);await child.exitCode;}''',
          );
        final process = await OwnedProcess.start(
          [Platform.resolvedExecutable, child.path],
          credentials: false,
          newSession: true,
        );
        final pid = Completer<int>();
        final lines = process.lines.listen((line) {
          final value = int.tryParse(line);
          if (value != null && !pid.isCompleted) pid.complete(value);
        });
        final nested = await pid.future.timeout(const Duration(seconds: 10));
        await process.stop();
        await lines.cancel();
        final watch = Stopwatch()..start();
        var running = true;
        while (watch.elapsed < const Duration(seconds: 3)) {
          final ps = await command([
            '/bin/ps',
            '-p',
            '$nested',
            '-o',
            'stat=',
          ], checked: false);
          final state = ps.stdout.toString().trim();
          running = state.isNotEmpty && !state.startsWith('Z');
          if (!running) break;
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        expect(running, isFalse);
      });
    },
  );
  test(
    'profile measurement keeps real resource samples within owned markers',
    () async {
      await withTemporaryDirectory('bloat-profile-measurement-test-', (
        root,
      ) async {
        final child = File('$root/child.dart')
          ..writeAsStringSync(
            '''import 'dart:convert';import 'dart:io';Future<void> main()async{stdout.writeln('BLOAT_FAKE_START '+jsonEncode({'pid':pid,'start':DateTime.now().toUtc().toIso8601String()}));await Future<void>.delayed(const Duration(milliseconds:2600));stdout.writeln('BLOAT_FAKE_END '+jsonEncode({'pid':pid,'end':DateTime.now().toUtc().toIso8601String()}));}''',
          );
        final result = await measureProfile(
          commandArguments: [Platform.resolvedExecutable, child.path],
          environment: {
            'PATH': Platform.environment['PATH'] ?? '/usr/bin:/bin',
          },
          prefix: 'BLOAT_FAKE_',
          output: root,
          seconds: 3,
        );
        expect(result.code, 0);
        final start = object(result.markers['start']),
            end = object(result.markers['end']);
        expect(end['pid'], start['pid']);
        final filtered = measuredSamples(result.samples, start, end);
        expect(filtered.length, greaterThanOrEqualTo(2));
        expect(resourceSummary(filtered)['sample_count'], filtered.length);
        expect(
          File('$root/resources.ndjson').readAsLinesSync().length,
          result.samples.length,
        );
      });
    },
    onPlatform: const {
      'windows': Skip('Requires the Unix ps resource sampler.'),
    },
  );
}
