import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

import 'alpha_install.dart';
import 'lib/tool_runtime.dart';

void main() {
  late Directory root;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('bloat-install-test-');
  });
  tearDown(() => root.delete(recursive: true));
  Future<String> slot(String name, int version) async {
    final path = '${root.path}/$name';
    await Directory('$path/Bloat.app').create(recursive: true);
    await File('$path/manifest.json').writeAsString(
      jsonEncode({'installer': 'bloat-private-alpha-v1', 'version': version}),
    );
    return path;
  }

  test(
    'install and replacement keep exactly one complete previous version',
    () async {
      for (var version = 1; version <= 3; version++) {
        await promote(root.path, await slot('staged-$version', version));
      }
      expect((await owned('${root.path}/current'))['version'], 3);
      expect((await owned('${root.path}/previous'))['version'], 2);
      expect(
        await root.list().where((e) => e.path.contains('.retired-')).toList(),
        isEmpty,
      );
    },
  );
  test(
    'failed promotion rolls current and previous back immediately',
    () async {
      await slot('current', 2);
      await slot('previous', 1);
      final staged = await slot('staged', 3);
      await expectLater(
        promote(
          root.path,
          staged,
          rename: (source, destination) async {
            if (source == staged) {
              throw const FileSystemException('Injected promotion failure');
            }
            await Directory(source).rename(destination);
          },
        ),
        throwsA(isA<FileSystemException>()),
      );
      expect((await owned('${root.path}/current'))['version'], 2);
      expect((await owned('${root.path}/previous'))['version'], 1);
      expect((await owned(staged))['version'], 3);
    },
  );
  test('interrupted swap restores a complete previous installation', () async {
    await slot('previous', 1);
    await recover(root.path);
    expect((await owned('${root.path}/current'))['version'], 1);
    expect(await Directory('${root.path}/previous').exists(), isFalse);
  });
  test('unrecognized current files are preserved', () async {
    final user = File('${root.path}/current/user-file');
    await user.create(recursive: true);
    await user.writeAsString('Keep this');
    await expectLater(
      promote(root.path, await slot('staged', 2)),
      throwsA(isA<ToolFailure>()),
    );
    expect(await user.readAsString(), 'Keep this');
  });
  test('symbolic-link slots cannot replace unrelated directories', () async {
    final unrelated = await slot('unrelated', 7);
    await Link('${root.path}/current').create(unrelated);
    await expectLater(
      promote(root.path, await slot('staged', 2)),
      throwsA(isA<ToolFailure>()),
    );
    expect((await owned(unrelated))['version'], 7);
    expect(await FileSystemEntity.isLink('${root.path}/current'), isTrue);
  });
  test('symbolic-link bundles cannot claim an owned installation', () async {
    final unrelated = await slot('unrelated', 7),
        staged = await slot('staged', 2);
    await Directory('$staged/Bloat.app').delete();
    await Link('$staged/Bloat.app').create('$unrelated/Bloat.app');
    await expectLater(promote(root.path, staged), throwsA(isA<ToolFailure>()));
    expect(await Directory('${root.path}/current').exists(), isFalse);
  });
}
