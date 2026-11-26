import 'dart:io';

import 'package:test/test.dart';

import 'lib/build_tools.dart';
import 'lib/macos_artifact.dart';
import 'lib/macos_signing.dart';
import 'lib/tool_runtime.dart';
import 'package_alpha.dart';

const fingerprint = '0123456789ABCDEF0123456789ABCDEF01234567';

class _Tools extends BuildTools {
  _Tools(Directory root) : super(root: root);
  final calls = <(List<String>, Map<String, String>?)>[];
  String requirement = localDesignatedRequirement(fingerprint);
  bool wrongCertificate = false;
  @override
  Future<ProcessResult> run(
    List<String> command, {
    Directory? cwd,
    Map<String, String>? environment,
    bool quiet = false,
  }) async {
    calls.add((command, environment));
    if (wrongCertificate && command.contains('--test-requirement')) {
      throw const ToolFailure('Certificate does not match.');
    }
    return ProcessResult(0, 0, '', '');
  }

  @override
  Future<ProcessResult> result(
    List<String> command, {
    Directory? cwd,
    Map<String, String>? environment,
  }) async {
    calls.add((command, environment));
    return ProcessResult(0, 0, 'designated => $requirement\n', '');
  }
}

void main() {
  late Directory root;
  late File configuration;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('bloat-signing-test-');
    configuration = File('${root.path}/$localSigningFile');
    await configuration.parent.create(recursive: true);
    addTearDown(() => root.delete(recursive: true));
  });

  test('absent signer is distinct from invalid configured signer', () async {
    expect(await localSigningIdentity(root), isNull);
    for (final value in [
      '',
      '-',
      'Bloat Local Development',
      '$fingerprint\nother',
    ]) {
      await configuration.writeAsString(value);
      await expectLater(
        localSigningIdentity(root),
        throwsA(isA<ToolFailure>()),
      );
    }
    await configuration.writeAsString('${fingerprint.toLowerCase()}\n');
    expect(await localSigningIdentity(root), fingerprint);
  });

  test(
    'normal app keeps its signer through build, restamping and audit',
    () async {
      await configuration.writeAsString(fingerprint);
      final tools = _Tools(root);
      await buildMacosArtifact(
        tools,
        mode: 'debug',
        kind: MacosArtifactKind.application,
        environment: {
          'FLUTTER_XCODE_CODE_SIGN_IDENTITY': '-',
          'EXPANDED_CODE_SIGN_IDENTITY': '-',
        },
      );
      final build = tools.calls.first;
      expect(build.$2?['FLUTTER_XCODE_CODE_SIGN_IDENTITY'], fingerprint);
      expect(
        build.$2?['FLUTTER_XCODE_BLOAT_LOCAL_SIGNING_IDENTITY'],
        fingerprint,
      );
      final finalize = tools.calls.singleWhere(
        (call) => call.$1.first == 'bash',
      );
      expect(finalize.$2?['BLOAT_CODE_SIGN_IDENTITY'], fingerprint);
      expect(
        tools.calls.where((call) => call.$1.contains('--test-requirement')),
        hasLength(1),
      );
      expect(
        tools.calls.where((call) => call.$1.contains('--requirements')),
        hasLength(1),
      );
    },
  );

  test('the Xcode signer survives cache cleanup and detects conflicting metadata', () async {
    final xcconfig = File('${root.path}/$localSigningXcconfig');
    await xcconfig.parent.create(recursive: true);
    await xcconfig.writeAsString(
      'BLOAT_LOCAL_SIGNING_IDENTITY = $fingerprint\n',
    );
    expect(await localSigningIdentity(root), fingerprint);
    final tools = _Tools(root);
    await buildMacosArtifact(
      tools,
      mode: 'debug',
      kind: MacosArtifactKind.application,
    );
    expect(
      tools.calls.first.$2?['FLUTTER_XCODE_CODE_SIGN_IDENTITY'],
      fingerprint,
    );
    await configuration.writeAsString(fingerprint);
    expect(await localSigningIdentity(root), fingerprint);
    await configuration.writeAsString(
      'FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF',
    );
    await expectLater(
      localSigningIdentity(root),
      throwsA(
        isA<ToolFailure>().having(
          (error) => error.message,
          'message',
          contains('disagree'),
        ),
      ),
    );
    await configuration.delete();
    expect(await localSigningIdentity(root), fingerprint);
    for (final value in [
      '',
      'BLOAT_LOCAL_SIGNING_IDENTITY = -\n',
      'BLOAT_LOCAL_SIGNING_IDENTITY = $fingerprint\nBLOAT_LOCAL_SIGNING_IDENTITY = $fingerprint\n',
    ]) {
      await xcconfig.writeAsString(value);
      await expectLater(
        localSigningIdentity(root),
        throwsA(isA<ToolFailure>()),
      );
    }
  });

  test(
    'synthetic fixtures never inherit the normal application signer',
    () async {
      await configuration.writeAsString(fingerprint);
      final tools = _Tools(root);
      await buildMacosArtifact(
        tools,
        mode: 'debug',
        kind: MacosArtifactKind.fixture,
        nativeWindows: true,
        environment: {'BLOAT_CODE_SIGN_IDENTITY': fingerprint},
      );
      expect(
        tools.calls.first.$2?['FLUTTER_XCODE_BLOAT_LOCAL_SIGNING_IDENTITY'],
        '-',
      );
      expect(
        tools.calls
            .singleWhere((call) => call.$1.first == 'bash')
            .$2?['BLOAT_CODE_SIGN_IDENTITY'],
        '-',
      );
      expect(
        tools.calls.where((call) => call.$1.contains('--test-requirement')),
        isEmpty,
      );
    },
  );

  test('signer validation rejects wrong certificate, hash-only and weak identities', () async {
    final tools = _Tools(root);
    await verifyLocalSigner(tools, '/fixture/Bloat.app', fingerprint);
    expect(
      tools.calls.first.$1,
      contains('=${localDesignatedRequirement(fingerprint)}'),
    );
    for (final requirement in [
      'identifier "dev.slopbot.bloat"',
      'cdhash H"$fingerprint"',
      'identifier "other.app" and certificate leaf = H"$fingerprint"',
    ]) {
      tools.requirement = requirement;
      await expectLater(
        verifyLocalSigner(tools, '/fixture/Bloat.app', fingerprint),
        throwsA(isA<ToolFailure>()),
      );
    }
    tools.requirement = localDesignatedRequirement(fingerprint);
    tools.wrongCertificate = true;
    await expectLater(
      verifyLocalSigner(tools, '/fixture/Bloat.app', fingerprint),
      throwsA(isA<ToolFailure>()),
    );
  });

  test('certificate prototype exception requires the verified signer', () {
    const signing =
        'CodeDirectory flags=0x10000(runtime)\nAuthority=Bloat Local Development';
    const entitlement = {
      'com.apple.security.app-sandbox': true,
      'com.apple.security.cs.disable-library-validation': true,
    };
    expect(
      () => releaseSigningPolicy(signing, entitlement),
      throwsA(isA<ToolFailure>()),
    );
    final policy = releaseSigningPolicy(
      signing,
      entitlement,
      verifiedLocalSigner: true,
    );
    expect(policy['local_certificate_library_validation_exception'], isTrue);
    expect(policy['local_adhoc_library_validation_exception'], isFalse);
    expect(
      () => releaseSigningPolicy(signing, {
        ...entitlement,
        'com.apple.security.get-task-allow': true,
      }, verifiedLocalSigner: true),
      throwsA(isA<ToolFailure>()),
    );
  });
}
