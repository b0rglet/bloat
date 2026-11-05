import 'dart:async';
import 'dart:io';

import 'lib/desktop_acceptance.dart';

Future<void> main() => cli(() async {
  await assertFramework('debug', 'BLOAT_UI_PREVIEW_READY', kernel: true);
  final destination = atRoot('apps/bloat/build/previews');
  Directory(destination).createSync(recursive: true);
  for (final palette in ['dark', 'light', 'oneDarkVivid', 'green', 'orange']) {
    final process = await OwnedProcess.start(
      [appBinary('debug')],
      directory: atRoot('apps/bloat'),
      environment: {
        ...Platform.environment,
        'BLOAT_UI_PREVIEW': '1',
        'BLOAT_UI_PALETTE': palette,
      },
      credentials: false,
    );
    final ready = Completer<int>();
    final reader = process.lines.listen((line) {
      final match = RegExp(r'BLOAT_UI_PREVIEW_READY (\d+)').firstMatch(line);
      if (match != null && !ready.isCompleted) {
        ready.complete(int.parse(match[1]!));
      }
    });
    try {
      final target = await ready.future.timeout(const Duration(seconds: 30));
      requireTool(
        target == process.pid,
        'The preview must own the captured window.',
      );
      final window = (await command([
        atRoot('.tools/capture-ui-preview'),
        '$target',
      ])).stdout.toString().trim();
      requireTool(
        RegExp(r'^\d+$').hasMatch(window),
        'The fixture did not expose its owned window.',
      );
      await Future<void>.delayed(const Duration(milliseconds: 400));
      final output = '$destination/native-$palette.png';
      await command([
        '/usr/sbin/screencapture',
        '-x',
        '-o',
        '-l',
        window,
        output,
      ]);
      stdout.writeln('Captured apps/bloat/build/previews/native-$palette.png');
    } finally {
      await process.stop();
      await reader.cancel();
    }
  }
});
