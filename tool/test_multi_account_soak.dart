/// Sustained, headless Release account ownership against disposable real Matrix.
/// Run only from an isolated Git worktree: this builds no normal app artifact.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import 'lib/build_tools.dart';
import 'lib/macos_signing.dart';
import 'lib/managed_process.dart';
import 'lib/matrix_probe.dart';
import 'lib/matrix_worker.dart';
import 'lib/quit_fixture.dart';
import 'lib/tool_runtime.dart';
import 'matrix_fixture.dart';
import 'matrix_clients.dart';

void check(bool value, String description) {
  if (!value) throw ToolFailure('Sustained multi-account check: $description.');
}

String? _ownedScratch;

class SoakOptions {
  SoakOptions(List<String> args) {
    final options = <String, String>{};
    for (final arg in args) {
      final match = RegExp(r'^--([a-z-]+)=(.+)$').firstMatch(arg);
      if (match == null || options.containsKey(match[1])) {
        throw const ToolFailure('Use unique --name=value sustained options.');
      }
      options[match[1]!] = match[2]!;
    }
    counts = (options.remove('counts') ?? '1,2,3,4')
        .split(',')
        .map(int.parse)
        .toList();
    seconds = (options.remove('seconds') ?? '180,180,180,14400')
        .split(',')
        .map(int.parse)
        .toList();
    cycle = int.parse(options.remove('cycle-seconds') ?? '900');
    quiet = int.parse(options.remove('quiet-seconds') ?? '300');
    interval = int.parse(options.remove('send-seconds') ?? '20');
    sample = int.parse(options.remove('sample-seconds') ?? '30');
    output = Directory(
      options.remove('output') ??
          '${repoRoot.path}/.tools/multi-account-soak-results',
    ).absolute;
    check(options.isEmpty, 'unknown option');
    check(
      counts.isNotEmpty &&
          counts.length == seconds.length &&
          counts.toSet().length == counts.length,
      'paired unique account counts and durations',
    );
    check(
      counts.every((count) => count >= 1 && count <= 4),
      'account count range',
    );
    check(
      seconds.every((duration) => duration >= 30 && duration <= 14400),
      'duration range 30..14400 seconds',
    );
    check(
      cycle >= 20 && cycle <= 3600 && quiet >= 5 && quiet < cycle,
      'cycle and quiet range',
    );
    check(
      interval >= 1 && interval <= 300 && sample >= 5 && sample <= 300,
      'send/sample interval bounds',
    );
  }
  late final List<int> counts, seconds;
  late final int cycle, quiet, interval, sample;
  late final Directory output;
  Map<String, Object> toJson() => {
    'counts': counts,
    'duration_seconds': seconds,
    'cycle_seconds': cycle,
    'quiet_seconds': quiet,
    'send_interval_seconds': interval,
    'sample_interval_seconds': sample,
    'outage_seconds': 3,
  };
}

Future<void> verifyIsolation() async {
  check(Platform.isMacOS, 'macOS headless host required');
  check(
    await File('${repoRoot.path}/.git').exists(),
    'isolated Git worktree required',
  );
  check(
    await localSigningIdentity(repoRoot) == null,
    'no local signing configuration',
  );
  check(
    !Platform.environment.keys.any(
      (key) =>
          key == 'BLOAT_CODE_SIGN_IDENTITY' ||
          key.startsWith('FLUTTER_XCODE_') && key.contains('SIGN'),
    ),
    'no inherited signing configuration',
  );
}

Future<void> addPeers(PeerFixture fixture, int count) async {
  for (final user in ['charlie', 'dana'].take(count > 2 ? count - 2 : 0)) {
    await fixture.server.register(user, fixture.password);
    final worker = await Worker.start(await buildWorker());
    fixture.clients.workers[user] = worker;
    await worker.call(
      'login',
      args: {
        'server': fixture.server.url,
        'user': user,
        'password': fixture.password,
        'path': '${fixture.root.path}/clients/$user',
        'secret': fixtureSecret(32),
      },
    );
    await worker.call('start_sync');
    await eventually(
      () async => (await worker.call('state'))['state'] == 'Online',
    );
    await worker.call('bootstrap', args: {'password': fixture.password});
    await eventually(
      () async => (await worker.call('security'))['verified'] == true,
    );
    fixture.clients.recovery[user] =
        await worker.call('enable_recovery') as String;
    await fixture.clients.workers['alice']!.call(
      'invite_member',
      args: {'room': fixture.room, 'user': '@$user:${fixture.server.name}'},
    );
    await worker.call('join', args: {'room': fixture.room});
    await eventually(
      () async => ((await worker.call('state'))['rooms'] as List).any(
        (room) => room['id'] == fixture.room,
      ),
    );
    await worker.call('open', args: {'room': fixture.room});
  }
}

Future<T> withSoakFixture<T>(
  int count,
  Future<T> Function(PeerFixture) action,
) async {
  // The parent owns this explicit scratch path. Keep the inherited TMPDIR
  // stable: changing compiler environment per fixture invalidates Cargo caches.
  final scratch = _ownedScratch;
  check(
    scratch != null && scratch.startsWith('/tmp/bloat-sustained-owner-'),
    'supervisor-owned scratch root',
  );
  check(
    scratch!.length + '/bloat-hs-socket-XXXXXX/server.sock'.length < 104,
    'bounded Darwin Unix socket pathname',
  );
  final root = await Directory(scratch).createTemp('fixture-$count-');
  await fixturePrivateDirectory(root);
  LocalMatrixServer? server;
  LocalClients? clients;
  try {
    server = await LocalMatrixServer.create(
      Directory('${root.path}/server'),
      socketRoot: Directory(scratch),
    );
    await server.start();
    final password = fixtureSecret(24);
    for (final user in ['alice', 'bob']) {
      await server.register(user, password);
    }
    clients = await LocalClients.create(
      server,
      Directory('${root.path}/clients'),
      {'alice': password, 'bob': password},
    );
    return await action(PeerFixture(root, server, clients, password));
  } finally {
    try {
      await clients?.close();
    } finally {
      try {
        await server?.stop();
      } finally {
        if (await root.exists()) await root.delete(recursive: true);
      }
    }
  }
}

Future<Set<String>> encryptedEvents(PeerFixture fixture, String token) async {
  final events = <String>{}, cursors = <String>{};
  String? from;
  for (var page = 0; page < 200; page++) {
    final path = Uri(
      path: '/_matrix/client/v3/rooms/${fixture.room}/messages',
      queryParameters: {'dir': 'b', 'limit': '100', 'from': ?from},
    );
    final response = await matrixRequest(
      fixture.server.url,
      path.toString(),
      token: token,
    ) as Map;
    final chunk = response['chunk'] as List;
    for (final value in chunk) {
      final event = value as Map;
      if (event['type'] != 'm.room.encrypted') continue;
      check(
        !(event['content'] as Map).containsKey('body'),
        'encrypted server event excludes plaintext body',
      );
      check(
        events.add(event['event_id'] as String),
        'server traversal has unique encrypted event IDs',
      );
    }
    final end = response['end'] as String?;
    if (chunk.isEmpty || end == null) return events;
    check(cursors.add(end) && end != from, 'server pagination progress');
    from = end;
  }
  throw const ToolFailure('Sustained server event audit exceeded 200 pages.');
}

Future<int> directoryBytes(Directory root) async {
  var bytes = 0;
  if (!await root.exists()) return 0;
  await for (final entity in root.list(recursive: true, followLinks: false)) {
    if (entity is File) {
      try {
        bytes += await entity.length();
      } on FileSystemException {
        // SQLite WALs can disappear between enumeration and stat.
        if (await entity.exists()) rethrow;
      }
    }
  }
  return bytes;
}

Future<Map<String, Object>> processResources(String role, int process) async {
  Future<String> query(String executable, List<String> args) async {
    final child = await Process.start(executable, args);
    try {
      final out = child.stdout.transform(utf8.decoder).join();
      final err = child.stderr.drain<void>();
      final code = await child.exitCode.timeout(const Duration(seconds: 10));
      final value = await out;
      await err;
      check(code == 0, '$role resource query');
      return value;
    } finally {
      child.kill(ProcessSignal.sigkill);
      await child.exitCode.timeout(const Duration(seconds: 5));
    }
  }

  final fields = (await query('/bin/ps', [
    '-p',
    '$process',
    '-o',
    'pid=,rss=,%cpu=,time=',
  ])).trim().split(RegExp(r'\s+'));
  check(
    fields.length == 4 && int.parse(fields[0]) == process,
    '$role process alive',
  );
  final threads = (await query('/bin/ps', [
    '-M',
    '-p',
    '$process',
    '-o',
    'pid=',
  ])).split('\n').where((line) => line.trim().isNotEmpty).length;
  final files = await query('/usr/sbin/lsof', [
    '-n',
    '-P',
    '-p',
    '$process',
    '-F',
    'f',
  ]);
  return {
    'role': role,
    'pid': process,
    'rss_kib': int.parse(fields[1]),
    'cpu_percent': double.parse(fields[2]),
    'cpu_time': fields[3],
    'threads': threads,
    'open_numeric_fds': files
        .split('\n')
        .where((line) => RegExp(r'^f[0-9]+$').hasMatch(line))
        .length,
  };
}

Future<Map<String, dynamic>> runSample(
  String executable,
  Map<String, String> environment,
  SoakOptions options,
  int count,
  int duration,
  IOSink evidence,
) async {
  final status = <String, dynamic>{
    'phase': 'setup',
    'count': count,
    'requested_retained_seconds': duration,
    'measured_retained_seconds': 0,
    'acknowledged_sends': 0,
    'reconnects': 0,
    'driver_source_sha256': sha256
        .convert(await File.fromUri(Platform.script).readAsBytes())
        .toString(),
  };
  Future<void> record(String kind, Map<String, dynamic> value) async {
    final now = DateTime.now().toUtc().toIso8601String();
    evidence.writeln(
      jsonEncode({'kind': kind, 'utc': now, 'count': count, ...value}),
    );
    await evidence.flush();
    status['phase'] = value['phase'] ?? kind;
    status['last_checkpoint_utc'] = now;
    if (value['pids'] case final Map pids) {
      status['original_host_pid'] = pids['host'];
    }
    if (value['snapshot'] case final Map snapshot) {
      status['measured_retained_seconds'] =
          (snapshot['elapsed_ms'] as num) / 1000;
      status['acknowledged_sends'] = snapshot['messages_sent'];
    }
    if (kind == 'reconnected') {
      status['reconnects'] = (status['reconnects'] as int) + 1;
    }
    if (kind == 'failure') status['failure'] = value;
    final next = File('${options.output.path}/status.json.next');
    await next.writeAsString(prettyJson(status));
    await next.rename('${options.output.path}/status.json');
  }

  return withSoakFixture(count, (fixture) async {
    // Also owned by toolMain's interruption finalizer. All close methods are
    // idempotent, and the second directory removal is explicitly conditional.
    registerToolCleanup(() async {
      await fixture.clients.close();
      await fixture.server.stop();
      if (await fixture.root.exists()) {
        await fixture.root.delete(recursive: true);
      }
    });
    await addPeers(fixture, count);
    final proxy = await FaultProxy.create(fixture.server.url);
    registerToolCleanup(proxy.close);
    final host = QuitProbeHost(
      await Process.start(
        executable,
        [],
        environment: environment,
        includeParentEnvironment: false,
      ),
    );
    var hostClosed = false;
    Future<void> closeHost() async {
      if (hostClosed) return;
      hostClosed = true;
      await host.close().timeout(const Duration(seconds: 15));
    }

    registerToolCleanup(closeHost);
    final appPath = '${fixture.root.path}/app';
    final pids = {
      'driver': pid,
      'host': host.process.pid,
      'homeserver': fixture.server.process!.pid,
      for (final entry in fixture.clients.workers.entries)
        'peer-${entry.key}': entry.value.process.pid,
    };
    await record('processes', {
      'pids': pids,
      'fixture_root': fixture.root.path,
      'socket_path': fixture.server.socketPath,
      'requested_seconds': duration,
    });
    try {
      await host
          .send({
            'server': proxy.url,
            'password': fixture.password,
            'recovery': fixture.clients.recovery,
            'path': appPath,
            'room': fixture.room,
            'count': count,
            'sustained': true,
            'host_timeout_seconds': duration + 600,
          })
          .timeout(const Duration(seconds: 10));
      final ready = Map<String, dynamic>.from(
        (await host.next(
              'ready',
              timeout: const Duration(seconds: 180),
            ))['record']
            as Map,
      );
      final owners = List<String>.from(ready['owners'] as List);
      check(
        owners.length == count && owners.toSet().length == count,
        'distinct retained owners',
      );
      final sessionRecord = await fixture.bob.call('record') as Map;
      final token =
          (jsonDecode(sessionRecord['session'] as String)['session']
                  as Map)['access_token']
              as String;
      final baseline = await encryptedEvents(fixture, token);
      final sent = <String>{};
      final clock = Stopwatch()..start();
      var sequence = 0, nextSend = 0, nextSample = 0, priorCycle = 0;
      var reconnects = 0, quietSamples = 0, trafficSamples = 0;
      String currentPhase() =>
          clock.elapsed.inSeconds % options.cycle <
              options.cycle - options.quiet
          ? 'traffic'
          : 'quiet';
      Future<Map<String, dynamic>> control(
        String operation, {
        int? sequence,
      }) async {
        await host
            .send({
              'command': 'control',
              'payload': {'operation': operation, 'sequence': ?sequence},
            })
            .timeout(const Duration(seconds: 10));
        final response = Map<String, dynamic>.from(
          (await host.next(
                'control',
                timeout: const Duration(seconds: 60),
              ))['record']
              as Map,
        );
        check(response['failed'] != true, 'host control $operation');
        check(
          response['accounts'] == count &&
              jsonEncode(response['owners']) == jsonEncode(owners),
          'same owners throughout sustained interval',
        );
        return response;
      }

      await record('retention-start', {
        'snapshot': ready,
        'baseline_encrypted_events': baseline.length,
      });
      while (clock.elapsed.inSeconds < duration) {
        final elapsed = clock.elapsed.inSeconds;
        final cycle = elapsed ~/ options.cycle;
        if (cycle > priorCycle) {
          priorCycle = cycle;
          final reconnect = Stopwatch()..start();
          await proxy.setOnline(false);
          await record('offline', {
            'snapshot': await control('offline'),
            'driver_elapsed_ms': clock.elapsedMilliseconds,
          });
          await Future<void>.delayed(const Duration(seconds: 3));
          await proxy.setOnline(true);
          await record('reconnected', {
            'snapshot': await control('online'),
            'outage_and_reconnect_ms': reconnect.elapsedMilliseconds,
            'driver_elapsed_ms': clock.elapsedMilliseconds,
          });
          reconnects++;
        }
        if (currentPhase() == 'traffic' && elapsed >= nextSend) {
          final delivery = await control('send', sequence: sequence);
          check(
            sent.add(delivery['event'] as String),
            'distinct send event IDs',
          );
          final peerClock = Stopwatch()..start();
          final matches = await eventually(() async {
            final messages = await fixture.bob.call(
              'messages',
              args: {'room': fixture.room},
            ) as List;
            final matches = messages
                .where(
                  (message) =>
                      message['body'] == delivery['body'] &&
                      message['event'] != null,
                )
                .toList();
            return matches.isEmpty ? null : matches;
          }) as List;
          check(
            matches.length == 1 &&
                (matches.single as Map)['event'] == delivery['event'],
            'independent decrypted peer exact delivery',
          );
          await record('delivery', {
            'sequence': sequence,
            'driver_elapsed_ms': clock.elapsedMilliseconds,
            'peer_after_host_ms': peerClock.elapsedMilliseconds,
            'snapshot': delivery,
          });
          sequence++;
          nextSend = clock.elapsed.inSeconds + options.interval;
        }
        if (elapsed >= nextSample) {
          final phase = currentPhase();
          final snapshot = await control('sample');
          final resources = <Map<String, Object>>[];
          for (final entry in pids.entries) {
            resources.add(await processResources(entry.key, entry.value));
          }
          await record('sample', {
            'phase': phase,
            'driver_elapsed_ms': clock.elapsedMilliseconds,
            'snapshot': snapshot,
            'processes': resources,
            'app_store_bytes': await directoryBytes(Directory(appPath)),
            'peer_store_bytes': await directoryBytes(
              Directory('${fixture.root.path}/clients'),
            ),
            'server_store_bytes': await directoryBytes(
              fixture.server.directory,
            ),
          });
          phase == 'quiet' ? quietSamples++ : trafficSamples++;
          nextSample = clock.elapsed.inSeconds + options.sample;
        }
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
      check(sequence > 0, 'sustained messages sent');
      if (duration >= options.cycle * 2) {
        check(
          reconnects > 0 && quietSamples > 0 && trafficSamples > 0,
          'covered reconnect, quiet and traffic phases',
        );
      }
      final finalEvents = await encryptedEvents(fixture, token);
      check(
        finalEvents.containsAll(baseline) &&
            finalEvents.difference(baseline).length == sent.length &&
            finalEvents.difference(baseline).containsAll(sent),
        'complete encrypted server event delta exactly equals send ledger',
      );
      final retained = await control('finish');
      await record('retention-finished', {
        'driver_elapsed_ms': clock.elapsedMilliseconds,
        'snapshot': retained,
        'encrypted_delta': sent.length,
        'exact_event_audit': true,
      });
      final result = Map<String, dynamic>.from(
        (await host.next(
              'finished',
              timeout: const Duration(seconds: 180),
            ))['record']
            as Map,
      );
      final exit = await host.process.exitCode.timeout(
        const Duration(seconds: 10),
      );
      check(
        exit == 0 &&
            result['passed'] == true &&
            result['accounts'] == count &&
            result['duplicate_rejected'] == true &&
            result['same_device_restore'] == true &&
            result['unpersisted_device_revoked'] == true &&
            result['journal_failure_restored'] == true &&
            (count == 1 || result['logout_isolated'] == true),
        'post-soak account acceptance',
      );
      check(
        result['sustained_messages'] == sequence &&
            (result['sustained_elapsed_ms'] as int) >= duration * 1000,
        'minimum sustained duration and message count',
      );
      final summary = {
        ...result,
        'requested_seconds': duration,
        'host_pid': host.process.pid,
        'encrypted_delta': sent.length,
        'exact_event_audit': true,
        'reconnects': reconnects,
        'quiet_samples': quietSamples,
        'traffic_samples': trafficSamples,
      };
      await record('passed', summary);
      stdout.writeln(
        'Sustained $count accounts passed: ${result['sustained_elapsed_ms']} ms, $sequence encrypted messages, $reconnects reconnects.',
      );
      return summary;
    } catch (error) {
      await record('failure', {
        'category': '${error.runtimeType}',
        if (error is ToolFailure) 'check': error.message,
      });
      rethrow;
    } finally {
      try {
        await closeHost();
      } finally {
        await proxy.close();
      }
    }
  });
}

Future<void> runWorker(List<String> args) async {
  final options = SoakOptions(args);
  await verifyIsolation();
  await options.output.create(recursive: true);
  check(
    !await File('${options.output.path}/checkpoints.jsonl').exists(),
    'fresh output directory',
  );
  final evidence = File('${options.output.path}/checkpoints.jsonl').openWrite();
  final tools = BuildTools();
  try {
    await File('${options.output.path}/configuration.json').writeAsString(
      prettyJson({
        ...options.toJson(),
        'revision': (await tools.output(['git', 'rev-parse', 'HEAD'])).trim(),
        'source_sha256': {
          for (final path in [
            'tool/test_multi_account_soak.dart',
            'tool/lib/quit_fixture.dart',
            'tool/quit_probe_host.swift',
            'tool/quit_probe_deadline.swift',
            'tool/test_quit_probe_deadline.swift',
            'tool/test_desktop_native.sh',
            'tool/matrix_fixture.dart',
            'apps/bloat/integration_test/multi_account_probe.dart',
            'packages/bloat_matrix/dnix.lock',
          ])
            path: sha256
                .convert(await File('${repoRoot.path}/$path').readAsBytes())
                .toString(),
        },
        'scope': 'Same Release host and NativeBackend owners retained during traffic, quiet windows and real proxy outages; final restore/logout acceptance occurs after retained interval. RAM-only synthetic credentials, no OS vault or UI.',
        'limits': 'Paced encrypted text and latest timelines only; excludes sustained media, threads, deep history browsing and visible UI/OS account UX. Backend delivery/readiness only; no visible Flutter latency. RSS/CPU/FD/thread/store trends are descriptive under shared machine load. History and encrypted stores legitimately accumulate. No memory ceiling or leak-freedom claim.',
      }),
    );
    final samples = <Map<String, dynamic>>[];
    await tools.locked(
      () => withQuitProbeHost(
        tools,
        target: 'integration_test/multi_account_probe.dart',
        outputName: 'multi-account-soak-host',
        exercise: (executable, environment, output) async {
          await File('${options.output.path}/host-artifact.json').writeAsString(
            prettyJson({
              'executable_sha256': sha256
                  .convert(await File(executable).readAsBytes())
                  .toString(),
              'build_log': '${output.path}/fixture-build.log',
              'framework_sha256': {
                for (final name in ['App', 'bloat_core'])
                  name: sha256
                      .convert(
                        await File(
                          '${File(executable).parent.parent.path}/Frameworks/$name.framework/$name',
                        ).readAsBytes(),
                      )
                      .toString(),
              },
            }),
          );
          for (var index = 0; index < options.counts.length; index++) {
            samples.add(
              await runSample(
                executable,
                environment,
                options,
                options.counts[index],
                options.seconds[index],
                evidence,
              ),
            );
            await File('${options.output.path}/results.json').writeAsString(
              prettyJson({
                'completed': samples.length,
                'requested': options.counts.length,
                'samples': samples,
              }),
            );
          }
        },
      ),
    );
  } catch (error) {
    if (error is ToolFailure || error is WorkerFailure) rethrow;
    throw ToolFailure(
      'Sustained fixture failed (${error.runtimeType}); inspect checkpoint evidence.',
    );
  } finally {
    await evidence.flush();
    await evidence.close();
  }
}

Future<void> main(List<String> args) => toolMain(() async {
  if (args.firstOrNull == '--owned-worker') {
    check(args.length >= 2, 'owned scratch argument');
    _ownedScratch = args[1];
    await runWorker(args.skip(2).toList());
    return;
  }
  final options = SoakOptions(args);
  await verifyIsolation();
  await options.output.create(recursive: true);
  check(
    !await File('${options.output.path}/checkpoints.jsonl').exists(),
    'fresh output directory',
  );
  final temporary = await Directory('/tmp')
      .createTemp('bloat-sustained-owner-');
  await fixturePrivateDirectory(temporary);
  ManagedProcess? owned;
  var outcome = 'failed';
  try {
    owned = await ManagedProcess.start(
      [
        Platform.resolvedExecutable,
        Platform.script.toFilePath(),
        '--owned-worker',
        temporary.path,
        ...args,
      ],
      directory: repoRoot.path,
      groupWrapper: '${repoRoot.path}/tool/lib/process_group.dart',
      environment: Platform.environment,
      mode: ProcessStartMode.inheritStdio,
    );
    final deadline =
        options.seconds.fold<int>(0, (a, b) => a + b) +
        options.counts.length * 600 +
        600;
    await File('${options.output.path}/ownership.json').writeAsString(
      prettyJson({
        'supervisor_pid': pid,
        'owned_process_group': owned.process.pid,
        'private_temporary_root': temporary.path,
        'overall_deadline_seconds': deadline,
      }),
    );
    final code = await owned.wait(
      owned.exitCode.timeout(Duration(seconds: deadline)),
    );
    check(code == 0, 'owned sustained worker exited successfully');
    outcome = 'passed';
  } on ProcessInterrupted {
    outcome = 'interrupted';
    rethrow;
  } finally {
    var stopped = false;
    try {
      await owned?.stop();
      stopped = true;
      await temporary.delete(recursive: true);
    } finally {
      final cleanup = {
        'outcome': outcome,
        'owned_processes_terminated_and_verified': stopped,
        'private_temporary_root_removed': !await temporary.exists(),
        'utc': DateTime.now().toUtc().toIso8601String(),
      };
      await File('${options.output.path}/cleanup.json')
          .writeAsString(prettyJson(cleanup));
      final status = File('${options.output.path}/status.json');
      final previous = await status.exists()
          ? jsonDecode(await status.readAsString()) as Map
          : {};
      await status.writeAsString(
        prettyJson({...previous, 'phase': outcome, 'cleanup': cleanup}),
      );
    }
  }
});
