import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'tool_runtime.dart' as runtime;

/// Injectable process boundary for build-tool tests. No app or FFI package is loaded.
class BuildTools {
  BuildTools({Directory? root}) : root = root ?? runtime.repoRoot;
  final Directory root;

  Future<ProcessResult> run(
    List<String> command, {
    Directory? cwd,
    Map<String, String>? environment,
    bool quiet = false,
  }) => runtime.runChecked(
    command,
    cwd: cwd ?? root,
    environment: environment,
    quiet: quiet,
  );

  Future<ProcessResult> result(
    List<String> command, {
    Directory? cwd,
    Map<String, String>? environment,
  }) async {
    final value = await Process.run(
      command.first,
      command.skip(1).toList(),
      workingDirectory: (cwd ?? root).path,
      environment: environment,
      includeParentEnvironment: environment == null,
    );
    if (value.exitCode != 0) {
      throw runtime.ToolFailure(
        '${command.first} failed (${value.exitCode}). ${value.stderr}',
        exitCode: value.exitCode,
      );
    }
    return value;
  }

  Future<String> output(
    List<String> command, {
    Directory? cwd,
    Map<String, String>? environment,
  }) => runtime.capture(command, cwd: cwd ?? root, environment: environment);

  Future<int> launch(
    List<String> command, {
    Directory? cwd,
    Map<String, String>? environment,
    Duration? timeout,
  }) async {
    final process = await Process.start(
      command.first,
      command.skip(1).toList(),
      workingDirectory: (cwd ?? root).path,
      environment: environment,
      includeParentEnvironment: environment == null,
      mode: ProcessStartMode.inheritStdio,
    );
    try {
      return await (timeout == null
          ? process.exitCode
          : process.exitCode.timeout(timeout));
    } on TimeoutException {
      process.kill(ProcessSignal.sigkill);
      await process.exitCode;
      throw runtime.ToolFailure('${command.first} timed out.');
    }
  }

  Future<void> logged(
    List<String> command,
    File log, {
    Directory? cwd,
    Map<String, String>? environment,
  }) async {
    // Resolve log-open errors before there is a build process to clean up.
    // Await each write: an IOSink can defer I/O errors and accumulate the entire
    // build output before its error is observed by close().
    final file = await log.open(mode: FileMode.write);
    var failed = false;
    try {
      final isolated = !Platform.isWindows;
      final arguments = isolated
          ? [
              Platform.resolvedExecutable,
              '${runtime.repoRoot.path}/tool/lib/process_group.dart',
              ...command,
            ]
          : command;
      final process = await Process.start(
        arguments.first,
        arguments.skip(1).toList(),
        workingDirectory: (cwd ?? root).path,
        environment: environment,
        includeParentEnvironment: environment == null,
      );
      final child = process;
      var pendingWrite = Future<void>.value();
      Future<void> pipe(Stream<List<int>> stream) async {
        await for (final bytes in stream) {
          final write = pendingWrite.then((_) async {
            await file.writeFrom(bytes);
          });
          pendingWrite = write;
          await write;
        }
      }

      final out = pipe(child.stdout), err = pipe(child.stderr);
      final completed = Future.wait([
        out,
        err,
        child.exitCode.then<void>((_) {}),
        child.stdin.close(),
      ], eagerError: true);
      try {
        await completed;
      } catch (_) {
        // The first output necessarily follows setsid() in the wrapper. Kill
        // the full build tree before releasing the shared output lock.
        if (isolated) {
          DynamicLibrary.process().lookupFunction<
            Int32 Function(Int32, Int32),
            int Function(int, int)
          >('kill')(-child.pid, ProcessSignal.sigkill.signalNumber);
        }
        child.kill(ProcessSignal.sigkill);
        await child.exitCode;
        try {
          await Future.wait([out, err]);
        } catch (_) {
          // Preserve a single sanitized failure after both streams settle.
        }
        throw runtime.ToolFailure(
          'Could not record ${command.first} output to ${log.path}.',
        );
      }
      final code = await child.exitCode;
      if (code != 0) {
        throw runtime.ToolFailure(
          '${command.first} failed; see ${log.path}.',
          exitCode: code,
        );
      }
    } catch (_) {
      failed = true;
      rethrow;
    } finally {
      try {
        await file.close();
      } catch (_) {
        if (!failed) rethrow;
      }
    }
  }

  Future<T> locked<T>(Future<T> Function() body) =>
      runtime.withDesktopBuildLock(body, root: root);
}

Future<int> reportTool(Future<void> Function() body) async {
  runtime.ensurePrivateUmask();
  try {
    await body();
    return 0;
  } on runtime.ToolFailure catch (error) {
    stderr.writeln(error);
    return error.exitCode;
  } on FormatException catch (error) {
    stderr.writeln(error.message);
    return 2;
  } catch (error) {
    stderr.writeln(error);
    return 1;
  }
}

String prettyJson(Object value) =>
    '${const JsonEncoder.withIndent('  ').convert(value)}\n';
