// Private one-use fixture credentials. The child environment contains only a
// FIFO name; secret payloads never enter arguments, logs or plaintext files.
import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'lib/tool_runtime.dart';

const fixtureCredentialKey = 'BLOAT_FIXTURE_CREDENTIAL_PIPE';
const credentialPipeKey = fixtureCredentialKey;
final _writers = <_PipeWriter>{};

bool isFixtureSecret(String name) =>
    name.startsWith('BLOAT_TEST_') &&
    ['PASSWORD', 'RECOVERY', 'TOKEN', 'SECRET', 'CONTROL'].any(name.contains);

Future<Map<String, String>> secureEnvironment(
  Map<String, String> environment, {
  String bundleIdentifier = 'dev.slopbot.bloat',
  Directory? home,
}) async {
  final result = Map<String, String>.of(environment);
  final values = <String, String>{};
  for (final key in result.keys.toList()) {
    if (isFixtureSecret(key)) values[key] = result.remove(key)!;
  }
  if (values.isEmpty) return result;
  registerToolCleanup(cleanupFixtureCredentials);
  final data = Uint8List.fromList(utf8.encode(jsonEncode(values)));
  if (data.length > 65536) {
    data.fillRange(0, data.length, 0);
    throw const ToolFailure(
      'Disposable fixture credentials exceed the pipe limit.',
    );
  }
  if (!RegExp(r'^[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+$')
      .hasMatch(bundleIdentifier)) {
    data.fillRange(0, data.length, 0);
    throw const ToolFailure('Invalid fixture bundle identity.');
  }
  if (Platform.isWindows) {
    data.fillRange(0, data.length, 0);
    throw const ToolFailure('Private fixture pipes require macOS or Linux.');
  }
  ensurePrivateUmask();
  Directory root;
  Directory? temporaryRoot;
  if (Platform.isMacOS) {
    final base = home?.path ?? Platform.environment['HOME'];
    if (base == null || base.isEmpty) {
      throw const ToolFailure('A fixture home is required.');
    }
    root = await privateDirectory(
      Directory(
        '$base/Library/Containers/$bundleIdentifier/Data/Library/Caches/bloat-fixture-pipes',
      ),
    );
  } else {
    root = await Directory.systemTemp.createTemp('bloat-fixture-pipes-');
    temporaryRoot = root;
  }
  final directory = await privateDirectory(
    Directory('${root.path}/${secureHex(16)}'),
  );
  final pipe = File('${directory.path}/credentials.fifo');
  final writer = _PipeWriter(pipe, directory, data, temporaryRoot);
  try {
    PosixTools.instance.fifo(pipe.path);
    _writers.add(writer);
    writer.start();
  } catch (_) {
    data.fillRange(0, data.length, 0);
    await directory.delete(recursive: true);
    if (temporaryRoot != null) await temporaryRoot.delete(recursive: true);
    rethrow;
  }
  result[fixtureCredentialKey] = pipe.path;
  return result;
}

class _PipeWriter {
  _PipeWriter(this.pipe, this.directory, this.data, this.temporaryRoot);
  final File pipe;
  final Directory directory;
  final Directory? temporaryRoot;
  final Uint8List data;
  final cancelled = Completer<void>();
  late final Future<void> completion;
  void start() => completion = _send();
  // A shared cancellation future in Future.any would retain every losing
  // listener during long builds. Polling bounds cleanup latency at 50 ms.
  Future<void> _pause() =>
      Future<void>.delayed(const Duration(milliseconds: 50));
  Future<void> _send() async {
    final posix = PosixTools.instance;
    var fd = -1;
    final buffer = calloc<Uint8>(data.length);
    buffer.asTypedList(data.length).setAll(0, data);
    data.fillRange(0, data.length, 0);
    try {
      while (!cancelled.isCompleted) {
        fd = posix.open(pipe.path, 1 | posix.nonBlock | posix.closeOnExec);
        if (fd >= 0) break;
        if (posix.errno != 6 && posix.errno != 4) return;
        await _pause();
      }
      if (fd < 0) return;
      var offset = 0;
      while (offset < data.length && !cancelled.isCompleted) {
        final written = posix.write(fd, buffer + offset, data.length - offset);
        if (written > 0) {
          offset += written;
        } else if (written < 0 && [4, 11, 35].contains(posix.errno)) {
          await _pause();
        } else {
          return;
        }
      }
    } finally {
      if (fd >= 0) posix.close(fd);
      buffer.asTypedList(data.length).fillRange(0, data.length, 0);
      calloc.free(buffer);
      try {
        await pipe.delete();
      } on FileSystemException {
        /* Child/cleanup already removed it. */
      }
      try {
        await directory.delete();
      } on FileSystemException {
        /* Owned path already removed. */
      }
      if (temporaryRoot != null) {
        try {
          await temporaryRoot!.delete();
        } on FileSystemException {
          /* Owned path already removed. */
        }
      }
      _writers.remove(this);
    }
  }
}

Future<void> cleanupFixtureCredentials() async {
  final pending = _writers.toList();
  for (final writer in pending) {
    if (!writer.cancelled.isCompleted) writer.cancelled.complete();
  }
  await Future.wait(pending.map((writer) => writer.completion));
}

int get activeFixtureCredentialWriters => _writers.length;
