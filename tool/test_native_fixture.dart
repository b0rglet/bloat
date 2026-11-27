import 'dart:io';

import 'package:test/test.dart';

import 'lib/tool_runtime.dart';

void main() {
  test('native fixture validates and snapshots the invoking checkout from a nested directory', () async {
    final root = await Directory.systemTemp.createTemp('bloat-fixture-source-');
    addTearDown(() => root.delete(recursive: true));
    Future<ProcessResult> git(List<String> args) async {
      final result = await Process.run(
        'git',
        args,
        workingDirectory: root.path,
      );
      expect(result.exitCode, 0, reason: result.stderr as String);
      return result;
    }

    final tool = await Directory('${root.path}/tool/lib')
        .create(recursive: true);
    final nested = await Directory('${root.path}/apps/nested')
        .create(recursive: true);
    final package = Directory('${root.path}/packages/bloat_matrix');
    final rust = await Directory('${package.path}/rust')
        .create(recursive: true);
    await File('${root.path}/AGENTS.md').writeAsString('Local test checkout');
    for (final name in ['dnix.json', 'dnix.lock', 'flake.nix', 'flake.lock']) {
      await File('${package.path}/$name').writeAsString('fixture\n');
    }
    final manifest = File('${rust.path}/Cargo.toml');
    await manifest.writeAsString('[features]\nfixture-diagnostics = []\n');
    await File('${repoRoot.path}/tool/lib/process_group.dart')
        .copy('${tool.path}/process_group.dart');
    final script = File('${root.path}/tool/fixture.dart');
    // Import the real code while its CLI runs inside a separate Git checkout.
    await script.writeAsString("""
import '${File('${repoRoot.path}/tool/lib/native_fixture.dart').uri}';
import '${File('${repoRoot.path}/tool/lib/tool_runtime.dart').uri}';
Future<void> main() => toolMain(() async { await nativeFixtureCheckout(); });
""");
    await git(['init', '-q']);
    await git(['add', '.']);
    await git([
      '-c',
      'user.name=Fixture',
      '-c',
      'user.email=fixture@example.invalid',
      '-c',
      'commit.gpgSign=false',
      'commit',
      '-qm',
      'seed',
    ]);
    Future<ProcessResult> runFixture() =>
        Process.run(Platform.resolvedExecutable, [
          '--packages=${repoRoot.path}/.dart_tool/package_config.json',
          script.path,
        ], workingDirectory: nested.path);

    final untracked = await File('${rust.path}/new.rs')
        .writeAsString('// new input\n');
    final missing = await runFixture();
    expect(missing.exitCode, isNot(0));
    expect(missing.stderr, contains('rust/new.rs'));
    await untracked.delete();

    // Break only the unstaged manifest. The helper should read these bytes
    // in its detached checkout, stop before Flutter and remove the worktree.
    await manifest.writeAsString('uncommitted local manifest\n');
    final baseline = (await git(['worktree', 'list', '--porcelain'])).stdout;
    final result = await runFixture();
    expect(result.exitCode, 1, reason: result.stderr as String);
    expect(
      result.stderr,
      contains('Could not identify the production Rust feature manifest'),
    );
    expect((await git(['worktree', 'list', '--porcelain'])).stdout, baseline);
    expect(await manifest.readAsString(), 'uncommitted local manifest\n');
  });
}
