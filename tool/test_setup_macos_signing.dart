import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

import 'lib/build_tools.dart';
import 'lib/macos_signing.dart';
import 'lib/tool_runtime.dart';
import 'setup_macos_signing.dart';

const _identity = '0123456789ABCDEF0123456789ABCDEF01234567';

class _Tools extends BuildTools {
  _Tools(Directory root) : super(root: root);
  int helperCalls = 0;
  final helperCommands = <List<String>>[];
  String fingerprint = _identity;
  bool fail = false;

  @override
  Future<ProcessResult> run(
    List<String> command, {
    Directory? cwd,
    Map<String, String>? environment,
    bool quiet = false,
  }) async => ProcessResult(0, 0, '', '');

  @override
  Future<String> output(
    List<String> command, {
    Directory? cwd,
    Map<String, String>? environment,
  }) async {
    helperCalls++;
    helperCommands.add(List.of(command));
    if (fail) throw const ToolFailure('Synthetic Keychain setup failure.');
    return jsonEncode({'fingerprint': fingerprint, 'created': false});
  }
}

void main() {
  const macosBuildLock = {
    'windows': Skip(
      "Requires the macOS signing workflow's POSIX desktop build lock.",
    ),
  };

  late Directory root;
  late _Tools tools;
  File config() => File(
    '${root.path}/apps/bloat/macos/Runner/Configs/LocalSigning.xcconfig',
  );
  setUp(() async {
    root = await Directory.systemTemp.createTemp('bloat-signing-setup-');
    tools = _Tools(root);
    addTearDown(() => root.delete(recursive: true));
  });

  test('setup consistently configures tool and direct Xcode builds', () async {
    expect(await setupMacosSigning(tools), _identity);
    expect(tools.helperCommands.single, hasLength(1));
    expect(await localSigningIdentity(root), _identity);
    final direct = await config().readAsString();
    expect(direct, contains('BLOAT_LOCAL_SIGNING_IDENTITY = $_identity'));
    expect(direct, contains('CODE_SIGN_STYLE = Manual'));
    expect(
      direct,
      contains(r'OTHER_CODE_SIGN_FLAGS = $(inherited) --timestamp=none'),
    );
    expect(await setupMacosSigning(tools), _identity);
    expect(tools.helperCommands.last.skip(1), [
      '--expected-fingerprint',
      _identity,
    ]);
    expect(await config().readAsString(), direct);
    expect(await File('${config().path}.tmp').exists(), isFalse);
    await File('${root.path}/$localSigningFile').delete();
    expect(await localSigningIdentity(root), _identity);
    expect(await setupMacosSigning(tools), _identity);
    expect(tools.helperCommands.last.skip(1), [
      '--expected-fingerprint',
      _identity,
    ]);
    expect(
      await File('${root.path}/$localSigningFile').readAsString(),
      '$_identity\n',
    );
    expect(await config().readAsString(), direct);
  }, onPlatform: macosBuildLock);

  test(
    'manual Xcode settings are preserved before any Keychain call',
    () async {
      await config().parent.create(recursive: true);
      await config().writeAsString('Manual settings\n');
      await expectLater(setupMacosSigning(tools), throwsA(isA<ToolFailure>()));
      expect(tools.helperCalls, 0);
      expect(await config().readAsString(), 'Manual settings\n');
      expect(await File('${root.path}/$localSigningFile').exists(), isFalse);
    },
  );

  test(
    'failed or malformed setup never configures an unusable signer',
    () async {
      tools.fail = true;
      await expectLater(setupMacosSigning(tools), throwsA(isA<ToolFailure>()));
      tools.fail = false;
      tools.fingerprint = 'malformed\nCODE_SIGN_IDENTITY = -';
      await expectLater(setupMacosSigning(tools), throwsA(isA<ToolFailure>()));
      expect(await localSigningIdentity(root), isNull);
      expect(await config().exists(), isFalse);
    },
  );

  test(
    'missing configured Keychain identity preserves both public records',
    () async {
      await setupMacosSigning(tools);
      final before = await config().readAsString();
      final cached = File('${root.path}/$localSigningFile');
      final cachedBefore = await cached.readAsString();
      tools.fail = true;
      await expectLater(setupMacosSigning(tools), throwsA(isA<ToolFailure>()));
      expect(tools.helperCommands.last.skip(1), [
        '--expected-fingerprint',
        _identity,
      ]);
      expect(await config().readAsString(), before);
      expect(await cached.readAsString(), cachedBefore);
      expect(await localSigningIdentity(root), _identity);
    },
    onPlatform: macosBuildLock,
  );

  test(
    'an unexpected identity change preserves the configured signer',
    () async {
      await setupMacosSigning(tools);
      final before = await config().readAsString();
      tools.fingerprint = 'A' * 40;
      await expectLater(setupMacosSigning(tools), throwsA(isA<ToolFailure>()));
      expect(tools.helperCommands.last.skip(1), [
        '--expected-fingerprint',
        _identity,
      ]);
      expect(await localSigningIdentity(root), _identity);
      expect(await config().readAsString(), before);
    },
    onPlatform: macosBuildLock,
  );
}
