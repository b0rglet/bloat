// Common Dart-only mechanics for local tools. No app or native-asset imports.
import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:math';

import 'package:ffi/ffi.dart';

import 'managed_process.dart';

Directory get repoRoot =>
    Directory.fromUri(Platform.script.resolve('.')).absolute.path
        .contains('${Platform.pathSeparator}tool')
    ? _findRepo(Directory.fromUri(Platform.script.resolve('.')))
    : _findRepo(Directory.current);

Directory _findRepo(Directory directory) {
  var current = directory.absolute;
  while (true) {
    if (File('${current.path}/AGENTS.md').existsSync() &&
        Directory('${current.path}/packages/bloat_matrix').existsSync()) {
      return current;
    }
    final parent = current.parent;
    if (parent.path == current.path) {
      throw const ToolFailure('Run this tool from the Bloat checkout.');
    }
    current = parent;
  }
}

class ToolFailure implements Exception {
  const ToolFailure(this.message, {this.exitCode = 1});
  final String message;
  final int exitCode;
  @override
  String toString() => message;
}

final _toolCleanups = <Future<void> Function()>{};
void registerToolCleanup(Future<void> Function() cleanup) =>
    _toolCleanups.add(cleanup);

Future<void> toolMain(FutureOr<void> Function() action) async {
  ensurePrivateUmask();
  ProcessInterrupted? interrupted;
  try {
    await withManagedProcesses(action);
  } on ProcessInterrupted catch (error) {
    interrupted = error;
    exitCode = error.exitCode;
  } on ToolFailure catch (error) {
    stderr.writeln(error.message);
    exitCode = error.exitCode;
  } on ProcessException catch (error) {
    stderr.writeln(
      'Could not execute ${error.executable}. Check the local toolchain.',
    );
    exitCode = 1;
  } finally {
    for (final cleanup in _toolCleanups.toList().reversed) {
      try {
        await cleanup();
      } catch (_) {
        stderr.writeln('Local fixture cleanup did not finish.');
        if (exitCode == 0) exitCode = 1;
      }
    }
  }
  // A raced Dart future cannot be cancelled. End the CLI after its children
  // and registered cleanup have finished, so it cannot resume and write later.
  if (interrupted != null) exit(interrupted.exitCode);
}

Future<ProcessResult> _execute(
  List<String> command, {
  Directory? cwd,
  Map<String, String>? environment,
  bool quiet = false,
  bool captureOutput = false,
}) => withManagedProcesses(() async {
  if (command.isEmpty) throw const ToolFailure('A command is required.');
  final owned = await ManagedProcess.start(
    command,
    directory: (cwd ?? repoRoot).path,
    groupWrapper: '${repoRoot.path}/tool/lib/process_group.dart',
    environment: environment,
  );
  final process = owned.process;
  // Drain both pipes immediately; waiting for one before the other can block.
  final output = <int>[], errors = <int>[];
  final out = process.stdout.forEach((bytes) {
    if (captureOutput) output.addAll(bytes);
    if (!quiet && !captureOutput) stdout.add(bytes);
  });
  final err = process.stderr.forEach((bytes) {
    if (captureOutput) errors.addAll(bytes);
    if (!quiet && !captureOutput) stderr.add(bytes);
  });
  int code;
  try {
    await owned.wait(
      Future.wait([
        out,
        err,
        process.stdin.close(),
        owned.exitCode.then<void>((_) {}),
      ], eagerError: true),
    );
    code = await owned.exitCode;
  } finally {
    await owned.stop();
  }
  // Build commands own a session; pid identifies its supervisor/process group.
  return ProcessResult(
    process.pid,
    code,
    utf8.decode(output, allowMalformed: true),
    utf8.decode(errors, allowMalformed: true),
  );
});

Future<ProcessResult> captureResult(
  List<String> command, {
  Directory? cwd,
  Map<String, String>? environment,
}) =>
    _execute(command, cwd: cwd, environment: environment, captureOutput: true);

Future<ProcessResult> runChecked(
  List<String> command, {
  Directory? cwd,
  Map<String, String>? environment,
  bool quiet = false,
}) async {
  final result = await _execute(
    command,
    cwd: cwd,
    environment: environment,
    quiet: quiet,
  );
  if (result.exitCode != 0) {
    // Arguments can contain fixture secrets; never interpolate them here.
    throw ToolFailure(
      'Local command failed: ${command.first} (exit ${result.exitCode}).',
      exitCode: result.exitCode,
    );
  }
  return result;
}

Future<String> capture(
  List<String> command, {
  Directory? cwd,
  Map<String, String>? environment,
}) async {
  final result = await _execute(
    command,
    cwd: cwd,
    environment: environment,
    captureOutput: true,
  );
  if (result.exitCode != 0) {
    throw ToolFailure(
      'Local command failed: ${command.first} (exit ${result.exitCode}).',
      exitCode: result.exitCode,
    );
  }
  return (result.stdout as String).trim();
}

String secureHex(int bytes) {
  final random = Random.secure();
  return List.generate(
    bytes,
    (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();
}

final class PosixTools {
  PosixTools._() : _lib = DynamicLibrary.process();
  static final instance = PosixTools._();
  final DynamicLibrary _lib;
  late final _open = _lib
      .lookupFunction<
        Int32 Function(Pointer<Utf8>, Int32, VarArgs<(Uint32,)>),
        int Function(Pointer<Utf8>, int, int)
      >('open');
  late final close = _lib
      .lookupFunction<Int32 Function(Int32), int Function(int)>('close');
  late final _flock = _lib
      .lookupFunction<Int32 Function(Int32, Int32), int Function(int, int)>(
        'flock',
      );
  late final _chmod = _lib
      .lookupFunction<
        Int32 Function(Pointer<Utf8>, Uint32),
        int Function(Pointer<Utf8>, int)
      >('chmod');
  late final _mkfifo = _lib
      .lookupFunction<
        Int32 Function(Pointer<Utf8>, Uint32),
        int Function(Pointer<Utf8>, int)
      >('mkfifo');
  late final _umask = _lib
      .lookupFunction<Uint32 Function(Uint32), int Function(int)>('umask');
  late final _errno = _lib
      .lookupFunction<Pointer<Int32> Function(), Pointer<Int32> Function()>(
        Platform.isMacOS ? '__error' : '__errno_location',
      );
  late final write = _lib
      .lookupFunction<
        IntPtr Function(Int32, Pointer<Uint8>, IntPtr),
        int Function(int, Pointer<Uint8>, int)
      >('write');
  int get errno => _errno().value;
  int get nonBlock => Platform.isMacOS ? 4 : 0x800;
  int get create => Platform.isMacOS ? 0x200 : 0x40;
  int get closeOnExec => Platform.isMacOS ? 0x1000000 : 0x80000;
  int open(String path, int flags, {int mode = 0x180}) {
    final name = path.toNativeUtf8();
    try {
      return _open(name, flags, mode);
    } finally {
      malloc.free(name);
    }
  }

  void privateUmask() => _umask(0x3f);
  void chmod(String path, int mode) {
    final name = path.toNativeUtf8();
    try {
      if (_chmod(name, mode) != 0) {
        throw const ToolFailure('Could not protect local fixture files.');
      }
    } finally {
      malloc.free(name);
    }
  }

  void fifo(String path) {
    final name = path.toNativeUtf8();
    try {
      if (_mkfifo(name, 0x180) != 0) {
        throw const ToolFailure('Could not create private fixture pipe.');
      }
    } finally {
      malloc.free(name);
    }
  }

  bool tryExclusiveLock(int fd) => _flock(fd, 2 | 4) == 0;
  void unlock(int fd) {
    _flock(fd, 8);
  }
}

void ensurePrivateUmask() {
  if (!Platform.isWindows) PosixTools.instance.privateUmask();
}

Future<Directory> privateDirectory(Directory directory) async {
  await directory.create(recursive: true);
  if (!Platform.isWindows) PosixTools.instance.chmod(directory.path, 0x1c0);
  return directory;
}

Future<void> writePrivate(File file, String value) async {
  await file.parent.create(recursive: true);
  await file.writeAsString(value, flush: true);
  if (!Platform.isWindows) PosixTools.instance.chmod(file.path, 0x180);
}

Future<T> withFileLock<T>(File file, Future<T> Function() action) async {
  if (Platform.isWindows) {
    throw const ToolFailure('Desktop tooling locks require macOS or Linux.');
  }
  await file.parent.create(recursive: true);
  final posix = PosixTools.instance;
  final fd = posix.open(file.path, 2 | posix.create | posix.closeOnExec);
  if (fd < 0) throw const ToolFailure('Could not open the local build lock.');
  try {
    if (!posix.tryExclusiveLock(fd)) {
      throw const ToolFailure(
        'Another desktop build or fixture owns the shared build outputs.',
      );
    }
    return await withManagedProcesses(action);
  } finally {
    // flock is file-description-owned, compatible with all migrated tools.
    posix.unlock(fd);
    posix.close(fd);
  }
}

Future<T> withDesktopBuildLock<T>(
  Future<T> Function() action, {
  Directory? root,
}) => withFileLock(
  File('${(root ?? repoRoot).path}/.tools/matrix-desktop.lock'),
  action,
);
