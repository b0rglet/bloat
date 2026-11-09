// A session-owning Dart child preserves cancellation of an entire fixture tree.
import 'dart:async';
import 'dart:ffi';
import 'dart:io';

Future<void> main(List<String> args) async {
  final inheritStdio = args.isNotEmpty && args.first == '--inherit-stdio';
  if (inheritStdio) args = args.sublist(1);
  if (args.isNotEmpty && args.first == '--') args = args.sublist(1);
  if (args.isEmpty || Platform.isWindows) {
    stderr.writeln('A POSIX fixture command is required.');
    exitCode = 2;
    return;
  }
  final session = DynamicLibrary.process()
      .lookupFunction<Int32 Function(), int Function()>('setsid')();
  if (session < 0) {
    stderr.writeln('Could not isolate the fixture process session.');
    exitCode = 1;
    return;
  }
  final child = await Process.start(
    args.first,
    args.skip(1).toList(),
    mode: inheritStdio
        ? ProcessStartMode.inheritStdio
        : ProcessStartMode.normal,
  );
  if (inheritStdio) {
    exitCode = await child.exitCode;
    return;
  }
  final out = stdout.addStream(child.stdout),
      err = stderr.addStream(child.stderr);
  final input = stdin.listen(child.stdin.add, onDone: child.stdin.close);
  try {
    exitCode = await child.exitCode;
    await out;
    await err;
  } finally {
    await input.cancel();
  }
}
