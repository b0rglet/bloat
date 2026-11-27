// Build the private-CA acceptance variant in an isolated checkout. Product
// manifests, trust settings and native hash references stay in the main tree.
import 'dart:ffi';
import 'dart:io';

import '../../packages/bloat_matrix/tool/native_build.dart'
    show nativeTarget, trackedNativeInputs;
import 'managed_process.dart' show withManagedProcessCleanup;
import 'tool_runtime.dart';

Future<Directory>? _fixture;
Future<Directory> nativeFixtureCheckout() => _fixture ??= _prepare();

Future<Directory> _prepare() async {
  final target = nativeTarget(
    Platform.operatingSystem,
    Abi.current().toString().split('_').last,
  );
  // A Git worktree omits untracked inputs. Apply the normal native-source
  // check in the caller's checkout before copying its current revision.
  await trackedNativeInputs(
    Directory('${repoRoot.path}/packages/bloat_matrix'),
  );
  final temporary = await Directory.systemTemp.createTemp(
    'bloat-native-fixture-',
  );
  final checkout = Directory('${temporary.path}/checkout');
  var attached = false;
  registerToolCleanup(
    () => withManagedProcessCleanup(() async {
      // Git may finish registering the checkout just before a signal unwinds its caller.
      if (attached || await File('${checkout.path}/.git').exists()) {
        await runChecked([
          'git',
          'worktree',
          'remove',
          '--force',
          checkout.path,
        ]);
      }
      if (await temporary.exists()) await temporary.delete(recursive: true);
      _fixture = null;
    }),
  );
  await runChecked([
    'git',
    'worktree',
    'add',
    '--detach',
    checkout.path,
    'HEAD',
  ]);
  attached = true;
  // Use the current working revision, including staged new source files.
  final patch = File('${temporary.path}/working.patch');
  await runChecked([
    'git',
    'diff',
    '--binary',
    '--no-ext-diff',
    '--output=${patch.path}',
    'HEAD',
  ]);
  if (await patch.length() != 0) {
    await runChecked([
      'git',
      'apply',
      '--index',
      '--whitespace=nowarn',
      patch.path,
    ], cwd: checkout);
  }
  final package = Directory('${checkout.path}/packages/bloat_matrix');
  final manifest = File('${package.path}/rust/Cargo.toml');
  final original = await manifest.readAsString();
  const section = '[features]\n';
  if (!original.contains(section) ||
      original.contains('default = ["fixture-diagnostics"]')) {
    throw const ToolFailure(
      'Could not identify the production Rust feature manifest.',
    );
  }
  await manifest.writeAsString(
    original.replaceFirst(
      section,
      '${section}default = ["fixture-diagnostics"]\n',
    ),
  );
  await runChecked([
    'git',
    'add',
    '--',
    'packages/bloat_matrix/rust/Cargo.toml',
  ], cwd: checkout);
  await runChecked([
    Platform.isWindows ? 'flutter.bat' : 'flutter',
    'pub',
    'get',
    '--offline',
  ], cwd: checkout);
  await runChecked([
    Platform.resolvedExecutable,
    'tool/update_native_lock.dart',
    target,
  ], cwd: package);
  await runChecked([
    Platform.resolvedExecutable,
    'tool/verify_native.dart',
    target,
  ], cwd: package);
  return checkout;
}
