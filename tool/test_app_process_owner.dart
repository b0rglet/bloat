// Real process ownership and crash release using only temporary lock files.
// This does not launch Bloat, read account storage, or activate any application.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'lib/build_tools.dart';
import 'lib/tool_runtime.dart';

const _identity = 'dev.slopbot.bloat.process-owner-test';

Future<void> main(List<String> arguments) => toolMain(() async {
  if (!Platform.isMacOS || arguments.isNotEmpty) {
    throw const ToolFailure('Run on macOS with no arguments.');
  }
  final tools = BuildTools();
  final parent = Directory('${tools.root.path}/.tools/desktop-services');
  await parent.create(recursive: true);
  final temporary = await parent.createTemp('app-process-owner-');
  registerToolCleanup(() => temporary.delete(recursive: true));
  final executable = '${temporary.path}/test-owner';
  await tools.run(
    [
      'xcrun',
      'swiftc',
      '-warnings-as-errors',
      'apps/bloat/macos/Runner/AppProcessOwner.swift',
      'tool/native_app_process_owner.swift',
      '-o',
      executable,
    ],
    environment: {
      ...Platform.environment,
      'DEVELOPER_DIR':
          Platform.environment['DEVELOPER_DIR'] ??
          '/Applications/Xcode.app/Contents/Developer',
    },
  );
  final support = await Directory('${temporary.path}/support').create();

  Future<_Child> child(String mode, {String identity = _identity}) =>
      _Child.start(executable, [mode, support.path, identity]);
  Future<String> probe({
    String identity = _identity,
    bool fails = false,
  }) async {
    final process = await child('probe', identity: identity);
    try {
      final line = await process.line.future.timeout(
        const Duration(seconds: 5),
      );
      final code = await process.exited.timeout(const Duration(seconds: 5));
      require(code == (fails ? 1 : 0), 'Unexpected probe exit $code: $line');
      if (line == null) {
        throw const ToolFailure('Probe did not report its result.');
      }
      return line;
    } finally {
      await process.stop();
    }
  }

  // The parent waits for the actual locked child, not a guessed startup delay.
  var owner = await child('hold');
  try {
    require(
      await owner.line.future.timeout(const Duration(seconds: 5)) ==
          'primary ${owner.process.pid}',
      'First process did not acquire ownership.',
    );
    for (var i = 0; i < 4; i++) {
      require(
        await probe() == 'secondary ${owner.process.pid}',
        'A second process acquired the same account-storage scope.',
      );
    }
    require(
      (await probe(identity: '$_identity.other')).startsWith('primary '),
      'Independent fixture identity could not start.',
    );
    owner.process.stdin.writeln('quit');
    await owner.process.stdin.flush();
    require(
      await owner.exited.timeout(const Duration(seconds: 5)) == 0,
      'Owner did not exit normally.',
    );
  } finally {
    await owner.stop();
  }
  require(
    (await probe()).startsWith('primary '),
    'Normal exit did not release ownership.',
  );

  owner = await child('hold');
  try {
    require(
      await owner.line.future.timeout(const Duration(seconds: 5)) ==
          'primary ${owner.process.pid}',
      'Replacement process did not acquire ownership.',
    );
    owner.process.kill(ProcessSignal.sigkill);
    await owner.exited.timeout(const Duration(seconds: 5));
  } finally {
    await owner.stop();
  }
  require(
    (await probe()).startsWith('primary '),
    'Kernel lock survived process death.',
  );

  // Exercise the exact startup guard, including its retained static lease and
  // direct secondary exit. No continuation may run in the rejected process.
  owner = await child('guard-hold');
  try {
    require(
      await owner.line.future.timeout(const Duration(seconds: 5)) ==
          'primary ${owner.process.pid}',
      'Repeated startup guard did not retain ownership.',
    );
    final secondary = await child('guard-probe');
    try {
      require(
        await secondary.exited.timeout(const Duration(seconds: 5)) == 0,
        'Secondary guard did not exit successfully.',
      );
      require(
        await secondary.line.future.timeout(const Duration(seconds: 5)) == null,
        'Rejected guard continued toward engine startup.',
      );
    } finally {
      await secondary.stop();
    }
    owner.process.stdin.writeln('quit');
    await owner.process.stdin.flush();
    await owner.exited.timeout(const Duration(seconds: 5));
  } finally {
    await owner.stop();
  }

  final lock = File('${support.path}/$_identity/primary-process.lock');
  await lock.writeAsString('2147483647\n');
  require(
    (await probe()).startsWith('primary '),
    'A stale PID blocked acquisition without a kernel owner.',
  );
  for (final invalid in ['', '.', '..', '../escape', 'with/slash']) {
    require(
      await probe(identity: invalid, fails: true) == 'unavailable',
      'Invalid application identity was accepted.',
    );
  }

  // Neither a symlink nor another file type can stand in for the lease inode.
  final target = File('${temporary.path}/untouched');
  await target.writeAsString('preserve');
  await lock.delete();
  await Link(lock.path).create(target.path);
  require(await probe(fails: true) == 'unavailable', 'Symlink lock accepted.');
  require(await target.readAsString() == 'preserve', 'Symlink target changed.');
  await Link(lock.path).delete();
  await Directory(lock.path).create();
  require(
    await probe(fails: true) == 'unavailable',
    'Directory lock accepted.',
  );
  await Directory(lock.path).delete();
  await lock.writeAsString('private');
  await Process.run('/bin/chmod', ['666', lock.path]);
  require(
    await probe(fails: true) == 'unavailable',
    'Non-private lock accepted.',
  );
  await lock.delete();
  require(
    (await probe()).startsWith('primary '),
    'Lock failure prevented a later valid acquisition.',
  );

  stdout.writeln(
    'Process ownership: competing launches, independent scopes, '
    'idempotent startup/secondary exit, normal/crash release, stale PID, '
    'close-on-exec and invalid locks passed.',
  );
});

void require(bool condition, String message) {
  if (!condition) throw ToolFailure(message);
}

class _Child {
  _Child(this.process) {
    exited = process.exitCode.then((code) {
      _finished = true;
      return code;
    });
    _output = process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .forEach((value) {
          if (!line.isCompleted) line.complete(value);
        })
        .then((_) {
          if (!line.isCompleted) line.complete(null);
        });
    _errors = process.stderr.drain<void>();
  }
  final Process process;
  final line = Completer<String?>();
  late final Future<int> exited;
  late final Future<void> _output, _errors;
  var _finished = false;

  static Future<_Child> start(String executable, List<String> arguments) async {
    final result = _Child(await Process.start(executable, arguments));
    registerToolCleanup(result.stop);
    return result;
  }

  Future<void> stop() async {
    if (!_finished) process.kill(ProcessSignal.sigkill);
    await exited;
    await Future.wait([_output, _errors]);
    await process.stdin.close();
  }
}
