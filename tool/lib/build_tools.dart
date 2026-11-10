import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'native_windows.dart';
import 'managed_process.dart';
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
    environment: nativeWindowBuildEnvironment(command, environment),
    quiet: quiet,
  );

  Future<ProcessResult> result(
    List<String> command, {
    Directory? cwd,
    Map<String, String>? environment,
  }) async {
    environment = nativeWindowBuildEnvironment(command, environment);
    final value = await runtime.captureResult(
      command,
      cwd: cwd ?? root,
      environment: environment,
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
  }) => runtime.capture(
    command,
    cwd: cwd ?? root,
    environment: nativeWindowBuildEnvironment(command, environment),
  );

  Future<int> launch(
    List<String> command, {
    Directory? cwd,
    Map<String, String>? environment,
    Duration? timeout,
  }) => withManagedProcesses(() async {
    final owned = await ManagedProcess.start(
      command,
      directory: (cwd ?? root).path,
      groupWrapper: '${runtime.repoRoot.path}/tool/lib/process_group.dart',
      environment: nativeWindowBuildEnvironment(command, environment),
      mode: ProcessStartMode.inheritStdio,
    );
    try {
      return await owned.wait(
        timeout == null ? owned.exitCode : owned.exitCode.timeout(timeout),
      );
    } on TimeoutException {
      throw runtime.ToolFailure('${command.first} timed out.');
    } finally {
      await owned.stop();
    }
  });

  Future<void> logged(
    List<String> command,
    File log, {
    Directory? cwd,
    Map<String, String>? environment,
    bool tee = false,
  }) => withManagedProcesses(() async {
    // Fail before starting a child if the output file cannot be opened.
    final file = await log.open(mode: FileMode.write);
    var failed = false;
    try {
      final owned = await ManagedProcess.start(
        command,
        directory: (cwd ?? root).path,
        groupWrapper: '${runtime.repoRoot.path}/tool/lib/process_group.dart',
        environment: nativeWindowBuildEnvironment(command, environment),
      );
      var pendingWrite = Future<void>.value();
      Future<void> pipe(Stream<List<int>> stream, IOSink output) async {
        await for (final bytes in stream) {
          final write = pendingWrite.then((_) async {
            await file.writeFrom(bytes);
            if (tee) {
              output.add(bytes);
              await output.flush();
            }
          });
          pendingWrite = write;
          await write;
        }
      }

      final child = owned.process;
      final out = pipe(child.stdout, stdout), err = pipe(child.stderr, stderr);
      try {
        try {
          await owned.wait(
            Future.wait([
              out,
              err,
              child.stdin.close(),
              owned.exitCode.then<void>((_) {}),
            ], eagerError: true),
          );
        } on ProcessInterrupted {
          rethrow;
        } catch (_) {
          throw runtime.ToolFailure(
            'Could not record ${command.first} output to ${log.path}.',
          );
        }
        final code = await owned.exitCode;
        if (code != 0) {
          throw runtime.ToolFailure(
            '${command.first} failed; see ${log.path}.',
            exitCode: code,
          );
        }
      } finally {
        await owned.stop();
        try {
          await Future.wait([out, err]);
        } catch (_) {
          // Retain the original log/cancellation failure after both pipes settle.
        }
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
  });

  Future<T> locked<T>(Future<T> Function() body) =>
      runtime.withDesktopBuildLock(body, root: root);
}

Future<int> reportTool(Future<void> Function() body) async {
  runtime.ensurePrivateUmask();
  try {
    await withManagedProcesses(body);
    return 0;
  } on ProcessInterrupted catch (error) {
    // Stop abandoned asynchronous tool work after its process scopes drained.
    exit(error.exitCode);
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
