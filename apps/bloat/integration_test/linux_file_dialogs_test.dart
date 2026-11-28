import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:desktop_services/desktop_services.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

// Drives the real GTK file chooser, clipboard and atomic exports of the Linux
// app. Run only on a disposable X11 display with a window manager and xdotool
// (BLOAT_LINUX_FILE_DIALOGS=1), never on a desktop with the user's files open:
// the test types paths into dialogs that it opens itself.
const _deadline = Duration(seconds: 30);

/// Runs xdotool and kills it at the deadline: an abandoned `--sync` command
/// would otherwise keep waiting until the test display goes away.
Future<ProcessResult> _run(List<String> arguments) async {
  final process = await Process.start('xdotool', arguments);
  final out = process.stdout.transform(utf8.decoder).join(),
      err = process.stderr.transform(utf8.decoder).join();
  final int code;
  try {
    code = await process.exitCode.timeout(_deadline);
  } on TimeoutException {
    process.kill(ProcessSignal.sigkill);
    await process.exitCode;
    await Future.wait([out, err]);
    throw StateError('xdotool ${arguments.first} did not finish in time.');
  }
  return ProcessResult(process.pid, code, await out, await err);
}

Future<void> _xdotool(List<String> arguments) async {
  final result = await _run(arguments);
  if (result.exitCode != 0) {
    throw StateError('xdotool ${arguments.first} failed: ${result.stderr}');
  }
}

/// Waits for the visible dialog titled [title] and activates it.
Future<void> _activate(String title) async {
  final search = await _run([
    'search',
    '--sync',
    '--onlyvisible',
    '--name',
    '^$title\$',
  ]);
  final window = (search.stdout as String).trim().split('\n').first;
  if (search.exitCode != 0 || window.isEmpty) {
    throw StateError('The "$title" dialog did not appear.');
  }
  await _xdotool(['windowactivate', '--sync', window]);
}

/// Waits for the dialog titled [title], then types [path] into it.
Future<void> _answer(String title, String path, {required bool save}) async {
  await _activate(title);
  await Future<void>.delayed(const Duration(milliseconds: 300));
  // The open dialog takes a location from Ctrl+L; the save dialog's name field
  // accepts a full path.
  await _xdotool(['key', '--clearmodifiers', save ? 'ctrl+a' : 'ctrl+l']);
  await _xdotool(['type', '--delay', '5', path]);
  await Future<void>.delayed(const Duration(milliseconds: 200));
  await _xdotool(['key', 'Return']);
}

Future<void> _cancel(String title) async {
  await _activate(title);
  await _xdotool(['key', 'Escape']);
}

Future<String> _read(DesktopFile file) async {
  final bytes = <int>[];
  await for (final chunk in file.openRead()) {
    bytes.addAll(chunk);
  }
  await file.close();
  return utf8.decode(bytes);
}

Future<Uint8List> _png() async {
  final recorder = ui.PictureRecorder();
  ui.Canvas(recorder).drawRect(
    const ui.Rect.fromLTWH(0, 0, 3, 2),
    ui.Paint()..color = const ui.Color(0xff3366cc),
  );
  final image = await recorder.endRecording().toImage(3, 2);
  final data = await image.toByteData(format: ui.ImageByteFormat.png);
  image.dispose();
  return data!.buffer.asUint8List();
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  final enabled =
      Platform.isLinux &&
      Platform.environment['BLOAT_LINUX_FILE_DIALOGS'] == '1';
  late Directory root;
  const files = DesktopServices();

  setUpAll(() async {
    if (!enabled) return;
    root = await Directory.systemTemp.createTemp('bloat-file-dialogs-');
  });
  tearDownAll(() async {
    if (enabled) await root.delete(recursive: true);
  });

  testWidgets('the GTK chooser selects files that stream from disk', (
    tester,
  ) async {
    final large = 'L' * (DesktopFile.chunkBytes * 2 + 3);
    await File('${root.path}/notes.txt').writeAsString('attached text');
    await File('${root.path}/large.bin').writeAsString(large);
    expect((await files.capabilities()).files, isTrue);
    final answered = _answer(
      'Choose Files',
      '${root.path}/notes.txt',
      save: false,
    );
    final picked = await files.files.pick().timeout(_deadline);
    await answered;
    expect(picked, hasLength(1));
    expect(picked.single.name, 'notes.txt');
    expect(picked.single.mime, 'text/plain');
    expect(picked.single.isStreamed, isTrue);
    expect(await _read(picked.single), 'attached text');

    final second = _answer(
      'Choose Files',
      '${root.path}/large.bin',
      save: false,
    );
    final largeFile = (await files.files.pick().timeout(_deadline)).single;
    await second;
    expect(largeFile.size, large.length);
    expect(await _read(largeFile), large);

    final cancelled = _cancel('Choose Files');
    await expectLater(
      files.files.pick().timeout(_deadline),
      throwsA(
        isA<DesktopException>().having(
          (error) => error.code,
          'code',
          DesktopErrorCode.cancelled,
        ),
      ),
    );
    await cancelled;
  }, skip: !enabled);

  testWidgets('saves replace the chosen file only when complete', (
    tester,
  ) async {
    final target = '${root.path}/saved.txt';
    final answered = _answer('Save File', target, save: true);
    expect(
      await files.files
          .save('suggested.txt', Uint8List.fromList(utf8.encode('saved once')))
          .timeout(_deadline),
      isTrue,
    );
    await answered;
    expect(await File(target).readAsString(), 'saved once');

    final streamed = '${root.path}/streamed.bin';
    final begun = _answer('Save File', streamed, save: true);
    final export = (await files.files
        .beginSave('export.bin')
        .timeout(_deadline))!;
    await begun;
    await export.write(Uint8List.fromList(utf8.encode('first ')));
    expect(File(streamed).existsSync(), isFalse);
    await export.write(Uint8List.fromList(utf8.encode('second')));
    await export.commit();
    expect(await File(streamed).readAsString(), 'first second');
    final leftovers = root.listSync().where(
      (entry) => entry.path.contains('.bloat-export-'),
    );
    expect(leftovers, isEmpty);

    final cancelled = _cancel('Save File');
    expect(await files.files.beginSave('x.bin').timeout(_deadline), isNull);
    await cancelled;
  }, skip: !enabled);

  testWidgets('a copied image pastes back as a PNG attachment', (tester) async {
    final png = await _png();
    await files.files.copyImage(png);
    final pasted = await files.files.paste().timeout(_deadline);
    expect(pasted, hasLength(1));
    expect(pasted.single.name, 'clipboard.png');
    expect(pasted.single.mime, 'image/png');
    final codec = await ui.instantiateImageCodec(pasted.single.bytes);
    final frame = await codec.getNextFrame();
    expect([frame.image.width, frame.image.height], [3, 2]);
    frame.image.dispose();
    codec.dispose();
    await Clipboard.setData(const ClipboardData(text: 'only text'));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 200)),
    );
    expect(await files.files.paste().timeout(_deadline), isEmpty);
  }, skip: !enabled);
}
