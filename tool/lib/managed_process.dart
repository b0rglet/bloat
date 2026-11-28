// Process ownership for local tools. This is unrelated to application quit.
import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

import 'windows_job.dart' show WindowsJobProcess;

final class ProcessInterrupted implements Exception {
  ProcessInterrupted(this.signal);
  final ProcessSignal signal;
  int get exitCode => 128 + signal.signalNumber;
  @override
  String toString() => 'Local tool interrupted by $signal.';
}

final _scopeKey = Object();
final _signals = _Signals();

final class _Signals {
  final scopes = <_Scope>{};
  final subscriptions = <StreamSubscription<ProcessSignal>>[];
  var generation = 0;
  ProcessSignal? interruption;

  void attach(_Scope scope) {
    if (scopes.isEmpty && !Platform.isWindows) {
      for (final signal in [
        ProcessSignal.sighup,
        ProcessSignal.sigint,
        ProcessSignal.sigterm,
      ]) {
        subscriptions.add(
          signal.watch().listen((value) {
            generation++;
            interruption = value;
            for (final scope in scopes.toList()) {
              scope.cancel(value);
            }
          }),
        );
      }
    }
    scopes.add(scope);
    if (generation > scope.generation) scope.cancel(interruption!);
  }

  Future<void> detach(_Scope scope) async {
    if (!scopes.remove(scope)) return;
    final old = scopes.isEmpty
        ? subscriptions.toList()
        : <StreamSubscription<ProcessSignal>>[];
    if (scopes.isEmpty) subscriptions.clear();
    await Future.wait([
      for (final subscription in old) subscription.cancel(),
      scope.cancelled.close(),
    ]);
  }
}

final class _Scope {
  _Scope(this.parent, {bool cleanup = false})
    : generation = parent?.generation ?? (cleanup ? _signals.generation : 0) {
    _signals.attach(this);
  }
  final _Scope? parent;
  final int generation;
  final processes = <ManagedProcess>{};
  final starting = <Future<void>>{};
  final cancelled = StreamController<void>.broadcast(sync: true);
  ProcessSignal? interruption;
  Future<void>? _stopping;

  Iterable<_Scope> get ancestors sync* {
    yield this;
    if (parent != null) yield* parent!.ancestors;
  }

  void cancel(ProcessSignal signal) {
    if (interruption != null) return;
    interruption = signal;
    cancelled.add(null);
    // Stop I/O owners to unwind the lexical action/finally chain. Do not race
    // the whole action: its restoration still owns the surrounding file lock.
    unawaited(stop().catchError((Object _) {}));
  }

  void check() {
    if (interruption case final signal?) throw ProcessInterrupted(signal);
    if (ancestors.any((scope) => scope._stopping != null)) {
      throw StateError('The local process scope is closing.');
    }
  }

  Future<void> stop() => _stopping ??= (() async {
    while (starting.isNotEmpty || processes.isNotEmpty) {
      await Future.wait(starting.toList());
      await Future.wait(processes.toList().map((process) => process.stop()));
    }
  })();
}

Future<T> _runScope<T>(_Scope scope, FutureOr<T> Function() action) async {
  try {
    scope.check();
    final result = await runZoned(
      () => Future<T>.sync(action),
      zoneValues: {_scopeKey: scope},
    );
    scope.check();
    return result;
  } finally {
    try {
      await scope.stop();
    } finally {
      await _signals.detach(scope);
    }
  }
}

/// All children finish before the surrounding lock's finally block runs.
Future<T> withManagedProcesses<T>(FutureOr<T> Function() action) =>
    _runScope(_Scope(Zone.current[_scopeKey] as _Scope?), action);

/// An explicitly requested restoration may start new commands after the first
/// interruption. It remains lexically inside its caller's lock, and a second
/// signal cancels these new children normally.
Future<T> withManagedProcessCleanup<T>(FutureOr<T> Function() action) async {
  final current = Zone.current[_scopeKey] as _Scope?;
  if (current?.interruption != null) await current!.stop();
  return _runScope(_Scope(null, cleanup: true), action);
}

final _kill = DynamicLibrary.process()
    .lookupFunction<Int32 Function(Int32, Int32), int Function(int, int)>(
      'kill',
    );
final _ownGroup = Platform.isWindows
    ? 0
    : DynamicLibrary.process().lookupFunction<Int32 Function(), int Function()>(
        'getpgrp',
      )();
final _errno = DynamicLibrary.process()
    .lookupFunction<Pointer<Int32> Function(), Pointer<Int32> Function()>(
      Platform.isMacOS ? '__error' : '__errno_location',
    );

bool _groupGone(int group) {
  // POSIX kill(..., 0) distinguishes an empty group from one for which the
  // caller lacks permission. ESRCH is 3 on both supported POSIX hosts.
  final errno = _errno();
  return _kill(-group, 0) != 0 && errno.value == 3;
}

final class _ProcessRow {
  _ProcessRow(this.pid, this.parent, this.group, this.status, this.started);
  final int pid, parent, group;
  final String status, started;
  bool get running => !status.startsWith('Z');
  bool same(_ProcessRow? other) =>
      other != null &&
      pid == other.pid &&
      group == other.group &&
      started == other.started;
}

final _access = DynamicLibrary.process()
    .lookupFunction<
      Int32 Function(Pointer<Utf8>, Int32),
      int Function(Pointer<Utf8>, int)
    >('access');

bool _executableFile(String path) {
  if (FileSystemEntity.typeSync(path) != FileSystemEntityType.file) {
    return false;
  }
  final native = path.toNativeUtf8();
  try {
    return _access(native, 1 /* X_OK */) == 0;
  } finally {
    malloc.free(native);
  }
}

const _psFallbacks = ['/bin/ps', '/usr/bin/ps'];

/// Finds ps as a shell would: the first executable file named ps in each PATH
/// entry, in order, then [fallbacks]. Hosts such as NixOS keep it elsewhere
/// (/run/current-system/sw/bin). Relative entries are skipped; they would
/// resolve against whichever directory a tool happens to run in.
String findPs({String? path, List<String> fallbacks = _psFallbacks}) {
  final entries = (path ?? Platform.environment['PATH'] ?? '').split(':');
  for (final candidate in [
    for (final entry in entries)
      if (entry.startsWith('/')) '$entry/ps',
    ...fallbacks,
  ]) {
    if (_executableFile(candidate)) return candidate;
  }
  throw StateError(
    'Could not find ps in PATH${[for (final path in fallbacks) ' or at $path'].join()}; '
    'local tools need it to stop the processes they start.',
  );
}

String? _ps;

Future<Map<int, _ProcessRow>> _processTable() async {
  final executable = _ps ??= findPs();
  final process = await Process.start(executable, [
    '-axo',
    'pid=,ppid=,pgid=,stat=,lstart=',
  ]);
  final output = StringBuffer();
  await Future.wait<void>([
    process.stdout.transform(utf8.decoder).forEach(output.write),
    process.stderr.drain<void>(),
    process.exitCode.then<void>((_) {}),
  ]).timeout(
    const Duration(seconds: 5),
    onTimeout: () {
      process.kill(ProcessSignal.sigkill);
      throw TimeoutException('Timed out inspecting owned processes.');
    },
  );
  if (await process.exitCode != 0) {
    throw StateError('Could not inspect owned processes.');
  }
  final rows = <int, _ProcessRow>{};
  for (final line in output.toString().split('\n')) {
    final match = RegExp(r'^\s*(\d+)\s+(\d+)\s+(\d+)\s+(\S+)\s+(.+)$')
        .firstMatch(line);
    if (match == null) continue;
    final row = _ProcessRow(
      int.parse(match[1]!),
      int.parse(match[2]!),
      int.parse(match[3]!),
      match[4]!,
      match[5]!,
    );
    rows[row.pid] = row;
  }
  return rows;
}

/// Retains group ownership after the wrapper exits. stop is idempotent so later
/// scope cleanup never signals an already released/recycled process identifier.
final class ManagedProcess {
  ManagedProcess._(this.process, this.isolated, this._scope, this._ownsScope) {
    exitCode = process.exitCode.then((value) {
      code = value;
      if (isolated) _groupRetired = _groupGone(process.pid);
      return value;
    });
  }
  final Process process;
  final bool isolated, _ownsScope;
  final _Scope _scope;
  late final Future<int> exitCode;
  int? code;
  Future<void>? _stopping;
  bool _stopped = false;
  bool _groupRetired = false;

  static Future<ManagedProcess> start(
    List<String> command, {
    required String directory,
    required String groupWrapper,
    Map<String, String>? environment,
    bool newSession = true,
    Duration? windowsStartupTimeout,
    ProcessStartMode mode = ProcessStartMode.normal,
  }) async {
    if (command.isEmpty) throw ArgumentError('A command is required.');
    final inherited = Zone.current[_scopeKey] as _Scope?;
    final scope = inherited ?? _Scope(null);
    final started = Completer<void>();
    try {
      scope.check();
      for (final owner in scope.ancestors) {
        owner.starting.add(started.future);
      }
      final isolated = newSession && !Platform.isWindows;
      final arguments = isolated
          ? [
              Platform.resolvedExecutable,
              groupWrapper,
              if (mode == ProcessStartMode.inheritStdio) '--inherit-stdio',
              '--',
              ...command,
            ]
          : command;
      final process = Platform.isWindows
          ? await WindowsJobProcess.start(
              command,
              directory: directory,
              environment: environment,
              mode: mode,
              startupTimeout: windowsStartupTimeout,
            )
          : await Process.start(
              arguments.first,
              arguments.skip(1).toList(),
              workingDirectory: directory,
              environment: environment,
              includeParentEnvironment: environment == null,
              mode: mode,
            );
      final owned = ManagedProcess._(
        process,
        isolated,
        scope,
        inherited == null,
      );
      for (final owner in scope.ancestors) {
        owner.processes.add(owned);
      }
      try {
        scope.check();
      } catch (_) {
        await owned.stop();
        rethrow;
      }
      return owned;
    } catch (_) {
      if (inherited == null && scope.processes.isEmpty) {
        await _signals.detach(scope);
      }
      rethrow;
    } finally {
      started.complete();
      for (final owner in scope.ancestors) {
        owner.starting.remove(started.future);
      }
    }
  }

  Future<T> wait<T>(Future<T> operation) async {
    checkInterrupted();
    final cancelled = Completer<T>();
    final subscription = _scope.cancelled.stream.listen((_) {
      unawaited(
        stop().then(
          (_) {
            cancelled.completeError(ProcessInterrupted(_scope.interruption!));
          },
          onError: (Object error, StackTrace stack) {
            cancelled.completeError(error, stack);
          },
        ),
      );
    });
    try {
      final value = await Future.any([operation, cancelled.future]);
      checkInterrupted();
      return value;
    } finally {
      await subscription.cancel();
    }
  }

  void checkInterrupted() {
    if (_scope.interruption case final signal?) {
      throw ProcessInterrupted(signal);
    }
  }

  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    if (_stopped) return false;
    var sent = false;
    if (isolated && code == null && !_groupRetired) {
      sent = _kill(-process.pid, signal.signalNumber) == 0;
    }
    if (code == null) sent = process.kill(signal) || sent;
    return sent;
  }

  Future<void> stop({Duration grace = const Duration(milliseconds: 500)}) =>
      _stopping ??= _stop(grace);

  Future<void> _stop(Duration grace) async {
    Object? inspectionFailure;
    final groups = <int, int>{if (isolated) process.pid: 0};
    final direct = <int, (_ProcessRow, int)>{};
    final members = <int, Map<int, _ProcessRow>>{};
    final retired = <int>{};
    Future<Map<int, _ProcessRow>?> inspect() async {
      try {
        return await _processTable();
      } on TimeoutException {
        // A busy host can temporarily delay ps. Require a full successful
        // snapshot before treating the process tree as verified.
        try {
          return await _processTable();
        } catch (error) {
          inspectionFailure ??= error;
          return null;
        }
      } catch (error) {
        inspectionFailure ??= error;
        return null;
      }
    }

    try {
      if (process is WindowsJobProcess) {
        process.kill();
        await exitCode;
        return;
      }
      // The wrapper has been reaped. Once the kernel reports the group empty,
      // its numeric identifier must never regain ownership if a PID is recycled.
      if (code != null &&
          (!isolated || _groupRetired || _groupGone(process.pid))) {
        _groupRetired = true;
        return;
      }
      if (!Platform.isWindows) {
        final wasReaped = code != null;
        final table = await inspect();
        if (table != null) {
          if (isolated && wasReaped && table[process.pid]?.running == true) {
            // The PID of our reaped wrapper now identifies another process.
            _groupRetired = true;
            return;
          }
          final depths = <int, int>{if (code == null) process.pid: 0};
          if (isolated) {
            for (final row in table.values.where(
              (row) => row.group == process.pid,
            )) {
              depths.putIfAbsent(row.pid, () => 1);
            }
          }
          var changed = true;
          while (changed) {
            changed = false;
            for (final row in table.values) {
              final parent = depths[row.parent];
              if (parent != null && !depths.containsKey(row.pid)) {
                depths[row.pid] = parent + 1;
                changed = true;
              }
            }
          }
          for (final entry in depths.entries) {
            final row = table[entry.key];
            if (row == null || row.pid == pid) continue;
            if (row.group != _ownGroup && row.group > 0) {
              (members[row.group] ??= {})[row.pid] = row;
              final previous = groups[row.group];
              if (previous == null || entry.value < previous) {
                groups[row.group] = entry.value;
              }
            } else if (row.pid != process.pid) {
              direct[row.pid] = (row, entry.value);
            }
          }
        }
      }
      final orderedGroups = groups.keys.toList()
        ..sort((a, b) => groups[b]!.compareTo(groups[a]!));
      final orderedDirect = direct.values.toList()
        ..sort((a, b) => b.$2.compareTo(a.$2));

      Future<void> signalDirect(ProcessSignal signal) async {
        if (direct.isEmpty) return;
        final now = await inspect();
        if (now == null) return;
        for (final (row, _) in orderedDirect) {
          if (row.same(now[row.pid]) && now[row.pid]!.running) {
            _kill(row.pid, signal.signalNumber);
          }
        }
      }

      // A group number can be reused while waiting for another group to
      // stop. Retain membership only while an original process identity
      // survives or the original wrapper is still the group's live leader.
      bool groupOwned(Map<int, _ProcessRow> now, int group) {
        if (retired.contains(group) || group == process.pid && _groupRetired) {
          return false;
        }
        final leader = now[group];
        final liveWrapper = group == process.pid && code == null;
        final prior = members[group] ??= {};
        final hasWitness = prior.values.any(
          (row) => row.same(now[row.pid]) && now[row.pid]!.running,
        );
        if (!hasWitness && !(liveWrapper && leader?.group == group)) {
          // The living wrapper may still be about to call setsid().
          if (!liveWrapper) retired.add(group);
          return false;
        }
        if (!liveWrapper &&
            leader?.running == true &&
            !leader!.same(prior[group])) {
          retired.add(group);
          return false;
        }
        for (final row in now.values.where(
          (r) => r.group == group && r.running,
        )) {
          prior[row.pid] = row;
        }
        return true;
      }

      Future<void> signalGroup(int group, ProcessSignal signal) async {
        final now = await inspect();
        if (now != null && groupOwned(now, group)) {
          _kill(-group, signal.signalNumber);
        }
      }

      Future<bool> remaining({int? group, bool includeLeader = true}) async {
        if (Platform.isWindows) return code == null;
        final now = await inspect();
        if (now == null) return includeLeader && code == null;
        if ((group == null ? groups.keys : [group]).any(
          (id) => groupOwned(now, id),
        )) {
          return true;
        }
        return group == null &&
            (includeLeader && code == null ||
                direct.values.any(
                  (item) =>
                      item.$1.same(now[item.$1.pid]) &&
                      now[item.$1.pid]!.running,
                ));
      }

      for (final group in orderedGroups) {
        await signalGroup(group, ProcessSignal.sigterm);
      }
      await signalDirect(ProcessSignal.sigterm);
      if (code == null) process.kill(ProcessSignal.sigterm);
      final deadline = DateTime.now().add(grace);
      while (await remaining() && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }

      // Stop nested sessions before killing an ancestor tool that owns its own
      // lock. All waits share one escalation deadline and ignore exited zombies.
      final killedBy = DateTime.now().add(const Duration(seconds: 3));
      for (final group in orderedGroups) {
        await signalGroup(group, ProcessSignal.sigkill);
        while (await remaining(group: group, includeLeader: false) &&
            DateTime.now().isBefore(killedBy)) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
      }
      await signalDirect(ProcessSignal.sigkill);
      if (code == null) process.kill(ProcessSignal.sigkill);
      await exitCode.timeout(const Duration(seconds: 5));
      // Cancellation can beat setsid(). After reaping the wrapper it cannot
      // create another group or descendant behind these final signals.
      for (final group in orderedGroups) {
        await signalGroup(group, ProcessSignal.sigkill);
      }
      while (await remaining(includeLeader: false) &&
          DateTime.now().isBefore(killedBy)) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      if (await remaining(includeLeader: false)) {
        throw StateError('Owned local processes did not finish termination.');
      }
      if (inspectionFailure case final failure?) {
        // A StateError explains itself, for example a missing ps.
        throw StateError(
          'Could not verify the complete local process cleanup (${failure is StateError ? failure.message : failure.runtimeType}).',
        );
      }
    } finally {
      // A failed inspection is reported after attempting direct child cleanup.
      _stopped = true;
      for (final owner in _scope.ancestors) {
        owner.processes.remove(this);
      }
      if (_ownsScope) await _signals.detach(_scope);
    }
  }
}
