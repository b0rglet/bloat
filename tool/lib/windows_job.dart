// Native Windows ownership for Dart tooling. The bootstrap joins the job before
// spawning the requested executable, so even its first descendant is owned.
import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'package:ffi/ffi.dart';

final _kernel = DynamicLibrary.open('kernel32.dll');
final _create = _kernel
    .lookupFunction<
      IntPtr Function(Pointer<Void>, Pointer<Utf16>),
      int Function(Pointer<Void>, Pointer<Utf16>)
    >('CreateJobObjectW');
final _open = _kernel
    .lookupFunction<
      IntPtr Function(Uint32, Int32, Pointer<Utf16>),
      int Function(int, int, Pointer<Utf16>)
    >('OpenJobObjectW');
final _assign = _kernel
    .lookupFunction<Int32 Function(IntPtr, IntPtr), int Function(int, int)>(
      'AssignProcessToJobObject',
    );
final _set = _kernel
    .lookupFunction<
      Int32 Function(IntPtr, Int32, Pointer<Void>, Uint32),
      int Function(int, int, Pointer<Void>, int)
    >('SetInformationJobObject');
final _query = _kernel
    .lookupFunction<
      Int32 Function(IntPtr, Int32, Pointer<Void>, Uint32, Pointer<Void>),
      int Function(int, int, Pointer<Void>, int, Pointer<Void>)
    >('QueryInformationJobObject');
final _terminate = _kernel
    .lookupFunction<Int32 Function(IntPtr, Uint32), int Function(int, int)>(
      'TerminateJobObject',
    );
final _openProcess = _kernel
    .lookupFunction<
      IntPtr Function(Uint32, Int32, Uint32),
      int Function(int, int, int)
    >('OpenProcess');
final _inJob = _kernel
    .lookupFunction<
      Int32 Function(IntPtr, IntPtr, Pointer<Int32>),
      int Function(int, int, Pointer<Int32>)
    >('IsProcessInJob');
final _wait = _kernel
    .lookupFunction<Uint32 Function(IntPtr, Uint32), int Function(int, int)>(
      'WaitForSingleObject',
    );

final _close = _kernel
    .lookupFunction<Int32 Function(IntPtr), int Function(int)>('CloseHandle');
final _setError = _kernel
    .lookupFunction<Void Function(Uint32), void Function(int)>('SetLastError');
final _error = _kernel.lookupFunction<Uint32 Function(), int Function()>(
  'GetLastError',
);

// A pagefile-backed 32-bit startup result is shared only for the handshake.
// Zero means starting, a positive value is the command PID, and a negative
// value is a Win32 spawn error. No command arguments or credentials are stored.
final _createMapping = _kernel
    .lookupFunction<
      IntPtr Function(
        IntPtr,
        Pointer<Void>,
        Uint32,
        Uint32,
        Uint32,
        Pointer<Utf16>,
      ),
      int Function(int, Pointer<Void>, int, int, int, Pointer<Utf16>)
    >('CreateFileMappingW');
final _openMapping = _kernel
    .lookupFunction<
      IntPtr Function(Uint32, Int32, Pointer<Utf16>),
      int Function(int, int, Pointer<Utf16>)
    >('OpenFileMappingW');
final _map = _kernel
    .lookupFunction<
      Pointer<Int32> Function(IntPtr, Uint32, Uint32, Uint32, UintPtr),
      Pointer<Int32> Function(int, int, int, int, int)
    >('MapViewOfFile');
final _unmap = _kernel
    .lookupFunction<
      Int32 Function(Pointer<Int32>),
      int Function(Pointer<Int32>)
    >('UnmapViewOfFile');

final class _StartupStatus {
  _StartupStatus._(this._handle, this.word);
  final int _handle;
  final Pointer<Int32> word;

  static _StartupStatus open(String jobName, {required bool create}) =>
      using((arena) {
        final name = '$jobName-pid'.toNativeUtf16(allocator: arena);
        final handle = create
            ? _createMapping(-1, nullptr, 4, 0, sizeOf<Int32>(), name)
            : _openMapping(2, 0, name);
        if (handle == 0) throw OSError('Open startup mapping', _error());
        final word = _map(handle, 2, 0, 0, sizeOf<Int32>());
        if (word == nullptr) {
          final error = _error();
          _close(handle);
          throw OSError('Map startup result', error);
        }
        return _StartupStatus._(handle, word);
      });

  void close() {
    _unmap(word);
    _close(_handle);
  }
}

final class _BasicLimits extends Struct {
  @Array(2)
  external Array<Int64> timeLimits;
  @Uint32()
  external int flags;
  @UintPtr()
  external int minWorkingSet;
  @UintPtr()
  external int maxWorkingSet;
  @Uint32()
  external int activeProcessLimit;
  @UintPtr()
  external int affinity;
  @Uint32()
  external int priority;
  @Uint32()
  external int schedulingClass;
}

final class _ExtendedLimits extends Struct {
  external _BasicLimits basic;
  @Array(6)
  external Array<Uint64> ioCounters;
  @Array(4)
  external Array<UintPtr> memoryLimits;
}

final class _Accounting extends Struct {
  @Array(4)
  external Array<Int64> times;
  @Uint32()
  external int pageFaults;
  @Uint32()
  external int total;
  @Uint32()
  external int active;
  @Uint32()
  external int terminated;
}

int _newJob(String name) => using((arena) {
  final limits = arena<_ExtendedLimits>();
  limits.ref.basic.flags = 0x2000; // JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
  final encoded = name.toNativeUtf16(allocator: arena);
  final create = _create;
  final getError = _error;
  _setError(0);
  final handle = create(nullptr, encoded);
  final error = getError();
  if (handle == 0) throw OSError('CreateJobObjectW', error);
  if (error == 183 ||
      _set(handle, 9, limits.cast(), sizeOf<_ExtendedLimits>()) == 0) {
    final code = error == 183 ? error : _error();
    _close(handle);
    throw OSError('Create exclusive kill-on-close job', code);
  }
  return handle;
});

// ActiveProcesses can reach zero before the process objects are signaled.
// Retain handles to the current members before terminating the job.
void _retainMembers(int job, List<int> members) {
  var capacity = 16;
  while (true) {
    final size = 8 + capacity * sizeOf<UintPtr>();
    final buffer = calloc<Uint8>(size);
    try {
      if (_query(job, 3, buffer.cast(), size, nullptr) == 0) {
        final error = _error();
        if (error != 234) throw OSError('Query job process IDs', error);
        capacity *= 2; // ERROR_MORE_DATA
        continue;
      }
      final count = buffer.cast<Uint32>()[1];
      final ids = (buffer + 8).cast<UintPtr>();
      using((arena) {
        final belongs = arena<Int32>();
        for (var i = 0; i < count; i++) {
          // SYNCHRONIZE | PROCESS_QUERY_LIMITED_INFORMATION
          final process = _openProcess(0x101000, 0, ids[i]);
          if (process == 0) {
            final error = _error();
            if (error == 87) continue; // Already exited.
            throw OSError('Open job member', error);
          }
          try {
            if (_inJob(process, job, belongs) == 0) {
              throw OSError('IsProcessInJob', _error());
            }
            if (belongs.value != 0) {
              members.add(process);
              continue;
            }
          } catch (_) {
            _close(process);
            rethrow;
          }
          _close(process); // PID was recycled outside this job.
        }
      });
      return;
    } finally {
      calloc.free(buffer);
    }
  }
}

void _stopJob(int job, List<int> members) {
  try {
    _retainMembers(job, members);
  } finally {
    if (_terminate(job, 1) == 0) throw OSError('TerminateJobObject', _error());
  }
}

Future<void> _reap(int job, List<int> members, {required bool stopping}) async {
  final info = calloc<_Accounting>();
  try {
    if (!stopping) _stopJob(job, members);
    final watch = Stopwatch()..start();
    while (true) {
      if (_query(job, 1, info.cast(), sizeOf<_Accounting>(), nullptr) == 0) {
        throw OSError('QueryInformationJobObject', _error());
      }
      members.removeWhere((process) {
        final result = _wait(process, 0);
        if (result == 258) return false; // WAIT_TIMEOUT
        if (result != 0) throw OSError('Wait for job member', _error());
        _close(process);
        return true;
      });
      if (info.ref.active == 0 && members.isEmpty) return;
      if (watch.elapsed >= const Duration(seconds: 5)) {
        throw StateError('The Windows job still has active processes.');
      }
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  } finally {
    for (final process in members) {
      _close(process);
    }
    calloc.free(info);
    _close(job);
  }
}

final class WindowsJobProcess implements Process {
  WindowsJobProcess._(this._launcher, this.pid, this._job) {
    exitCode = _launcher.exitCode.then((code) async {
      // The executable may have exited while a grandchild still holds stdout.
      final job = _job!;
      _job = null;
      await _reap(job, _members, stopping: _stopping);
      return code;
    });
    exitCode.ignore();
  }
  final Process _launcher;
  final _members = <int>[];
  bool _stopping = false;
  int? _job;
  @override
  final int pid;
  @override
  late final Future<int> exitCode;
  @override
  IOSink get stdin => _launcher.stdin;
  @override
  Stream<List<int>> get stdout => _launcher.stdout;
  @override
  Stream<List<int>> get stderr => _launcher.stderr;
  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    final job = _job;
    if (job == null) return false;
    if (!_stopping) {
      _stopping = true;
      _stopJob(job, _members);
    }
    return true;
  }

  static Future<WindowsJobProcess> start(
    List<String> command, {
    required String directory,
    required Map<String, String>? environment,
    required ProcessStartMode mode,
    Duration? startupTimeout,
  }) async {
    final watch = Stopwatch()..start();
    final package = await Isolate.resolvePackageUri(
      Uri.parse('package:bloat_workspace/'),
    );
    if (package == null) throw StateError('Missing Bloat workspace package.');
    final script = package.resolve('../tool/lib/windows_job.dart').toFilePath();
    final random = Random.secure();
    final name =
        'Local\\BloatTool-${List.generate(16, (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0')).join()}';
    final status = _StartupStatus.open(name, create: true);
    try {
      final job = _newJob(name);
      Process? launcher;
      try {
        final packageConfig = await Isolate.packageConfig;
        launcher = await Process.start(
          File(Platform.resolvedExecutable).parent.uri
              .resolve('dartvm.exe')
              .toFilePath(),
          [
            if (packageConfig != null) '--packages=$packageConfig',
            script,
            name,
            ...command,
          ],
          workingDirectory: directory,
          environment: environment,
          includeParentEnvironment: environment == null,
          mode: mode,
        );
        var exited = false;
        unawaited(
          launcher.exitCode.then((_) {
            exited = true;
          }),
        );
        int childPid;
        while ((childPid = status.word.value) == 0) {
          if (startupTimeout != null && watch.elapsed >= startupTimeout) {
            throw TimeoutException(
              'Windows command startup timed out.',
              startupTimeout,
            );
          }
          if (exited || watch.elapsed >= const Duration(seconds: 15)) {
            throw ProcessException(
              command.first,
              const [],
              'Windows job bootstrap failed.',
            );
          }
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        if (childPid <= 0) {
          throw ProcessException(
            command.first,
            const [],
            'Windows child did not start.',
            -childPid,
          );
        }
        return WindowsJobProcess._(launcher, childPid, job);
      } catch (_) {
        launcher?.kill();
        try {
          await _reap(job, [], stopping: false);
        } finally {
          if (launcher != null) await launcher.exitCode;
        }
        rethrow;
      }
    } finally {
      status.close();
    }
  }
}

/// The parent owns the remaining job handle before any child can start. The
/// real child's stdio is inherited unchanged, and its PID is published atomically.
Future<void> main(List<String> args) async {
  final status = _StartupStatus.open(args.first, create: false);
  try {
    using((arena) {
      final job = _open(
        1,
        0,
        args.first.toNativeUtf16(allocator: arena),
      ); // JOB_OBJECT_ASSIGN_PROCESS
      if (job == 0) throw OSError('OpenJobObjectW', _error());
      try {
        if (_assign(job, -1) == 0) {
          throw OSError(
            'AssignProcessToJobObject',
            _error(),
          ); // Current process pseudo-handle.
        }
      } finally {
        _close(job);
      }
    });
    final child = await Process.start(
      args[1],
      args.sublist(2),
      mode: ProcessStartMode.inheritStdio,
    );
    status.word.value = child.pid;
    exitCode = await child.exitCode;
  } on ProcessException catch (error) {
    status.word.value = error.errorCode == 0 ? -1 : -error.errorCode.abs();
    exitCode = 1;
  } on OSError catch (error) {
    status.word.value = error.errorCode == 0 ? -1 : -error.errorCode.abs();
    exitCode = 1;
  } finally {
    status.close();
  }
}
