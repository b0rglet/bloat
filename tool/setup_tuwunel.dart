// Source-build the pinned Rust homeserver used by local Dart fixtures.
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import 'lib/tool_runtime.dart';

const tuwunelVersion = '1.9.4';
const tuwunelSourceHash = 'sha256-TuX1JOCTOaynGho9lGpBKjuoJQXT69kp25FM99rDGcg=';
const tuwunelFederationPatchSha256 =
    '7a7070a46a8b8df303b2348f8173c3e480ec63c585b74edf9166929222ea536d';
const _features =
    'brotli_compression,direct_tls,element_hacks,gzip_compression,media_thumbnail,release_max_log_level,url_preview,zstd_compression';

Future<Directory> tuwunelBinaries({
  bool rebuild = false,
  bool federationCa = false,
}) async {
  ensurePrivateUmask();
  final patch = File('${repoRoot.path}/tool/patches/tuwunel-fixture-ca.patch');
  if (federationCa &&
      sha256.convert(await patch.readAsBytes()).toString() !=
          tuwunelFederationPatchSha256) {
    throw const ToolFailure('The fixture TLS patch hash changed.');
  }
  final output = await privateDirectory(
    Directory(
      '${repoRoot.path}/.tools/tuwunel${federationCa ? '-federation' : ''}-bin',
    ),
  );
  final receipt = File('${output.path}/source-build.json');
  final binary = File('${output.path}/tuwunel');
  final identity = <String, Object>{
    'version': tuwunelVersion,
    'source_hash': tuwunelSourceHash,
    'compiler': await capture(['rustc', '+1.99.1', '--version']),
    'features': _features,
    'target': Platform.operatingSystem,
    if (federationCa) 'fixture_patch_sha256': tuwunelFederationPatchSha256,
  };
  if (!rebuild && await receipt.exists() && await binary.exists()) {
    final saved =
        jsonDecode(await receipt.readAsString()) as Map<String, dynamic>;
    if (jsonEncode(saved['source']) == jsonEncode(identity) &&
        saved['sha256'] ==
            sha256.convert(await binary.readAsBytes()).toString()) {
      return output;
    }
  }
  await withFileLock(File('${output.path}/build.lock'), () async {
    final source = Directory('${repoRoot.path}/.tools/tuwunel-source');
    final uri = 'git+${repoRoot.uri}?dir=packages/bloat_matrix';
    final expression =
        'let f = builtins.getFlake ${jsonEncode(uri)}; '
        'p = import f.inputs.dnix.inputs.nixpkgs { system = builtins.currentSystem; }; '
        'in p.matrix-tuwunel.src';
    await runChecked([
      'nix',
      '--extra-experimental-features',
      'nix-command flakes',
      'build',
      '--option',
      'builders',
      '',
      '--impure',
      '--out-link',
      source.path,
      '--expr',
      expression,
    ]);
    if (await capture([
          'nix',
          '--extra-experimental-features',
          'nix-command',
          'hash',
          'path',
          await source.resolveSymbolicLinks(),
        ]) !=
        tuwunelSourceHash) {
      throw const ToolFailure('The fixture homeserver source hash changed.');
    }
    // The source is hash-verified by the pinned Nix derivation. Build its locked
    // Cargo graph directly: the Nix binary package has a Darwin RocksDB linker
    // defect; the portable upstream static build avoids that packaging defect.
    var buildSource = source;
    if (federationCa) {
      buildSource = Directory(
        '${repoRoot.path}/.tools/tuwunel-federation-source',
      );
      if (await buildSource.exists()) await buildSource.delete(recursive: true);
      await runChecked([
        '/bin/cp',
        '-R',
        await source.resolveSymbolicLinks(),
        buildSource.path,
      ]);
      await runChecked(['chmod', '-R', 'u+w', buildSource.path]);
      await runChecked([
        'patch',
        '--batch',
        '--forward',
        '-p1',
        '--input',
        patch.path,
      ], cwd: buildSource);
    }
    // Both variants reuse Cargo's target tree. Its internal lock is released
    // when Cargo exits, so our lock must also cover publication and the receipt.
    await withFileLock(File('${repoRoot.path}/.tools/tuwunel-build.lock'), () async {
      final target = Directory('${repoRoot.path}/.tools/tuwunel-build');
      final environment = <String, String>{
        ...Platform.environment,
        'CARGO_BUILD_JOBS': '2',
        'RUMA_UNSTABLE_EXHAUSTIVE_TYPES': 'true',
        if (Platform.isMacOS)
          'DEVELOPER_DIR': '/Applications/Xcode.app/Contents/Developer',
      };
      await runChecked(
        [
          'cargo',
          '+1.99.1',
          'build',
          '--locked',
          '--release',
          '--no-default-features',
          '--features',
          _features,
          '--target-dir',
          target.path,
          '-p',
          'tuwunel',
        ],
        cwd: buildSource,
        environment: environment,
      );
      final built = File('${target.path}/release/tuwunel');
      final next = await built.copy('${binary.path}.next');
      PosixTools.instance.chmod(next.path, 0x1c0);
      await next.rename(binary.path);
      await writePrivate(
        receipt,
        '${const JsonEncoder.withIndent('  ').convert({'source': identity, 'cargo_lock_sha256': sha256.convert(await File('${source.path}/Cargo.lock').readAsBytes()).toString(), 'sha256': sha256.convert(await binary.readAsBytes()).toString()})}\n',
      );
    });
  });
  return output;
}

class PreparedTuwunel {
  const PreparedTuwunel(this.binaries, this.configFile, this.unixSocketPath);
  final Directory binaries;
  final File configFile;
  final String unixSocketPath;
  List<String> get command => [
    '${binaries.path}/tuwunel',
    '-c',
    configFile.path,
    '--worker-threads',
    '2',
  ];
}

/// The public Dart gateway owns its port. Only the real Rust server owns the
/// fresh private Unix socket; nonce readiness cannot be served by another PID.
Future<PreparedTuwunel> prepareTuwunel(
  Directory directory, {
  required String name,
  required String unixSocketPath,
  required String publicBaseUrl,
  Map<String, dynamic> extraConfig = const {},
  bool federationCa = false,
}) async {
  final binaries = await tuwunelBinaries(federationCa: federationCa);
  await privateDirectory(directory);
  final global = <String, dynamic>{
    'server_name': name,
    'database_path': '${directory.path}/database',
    'address': <String>[],
    'port': 0,
    'unix_socket_path': unixSocketPath,
    'unix_socket_perms': 600,
    'allow_federation': false,
    // Fixtures use literal loopback endpoints and never need external DNS.
    // This also avoids macOS scoped IPv6 entries unsupported by Hickory.
    'dns_servers': ['127.0.0.1:9'],
    'allow_registration': true,
    'yes_i_am_very_very_sure_i_want_an_open_registration_server_prone_to_abuse':
        true,
    'new_user_displayname_suffix': '',
    'cache_capacity_modifier': 0.05,
    'db_cache_capacity_mb': 32.0,
    'db_write_buffer_capacity_mb': 16.0,
    'log': 'warn',
    'startup_netburst': false,
    'oidc_require_client_approval': false,
    'oidc_registration_require_client_uri': false,
    'well_known': {'client': publicBaseUrl},
    ...extraConfig,
  };
  final config = File('${directory.path}/tuwunel.toml');
  await writePrivate(config, encodeToolToml({'global': global}));
  return PreparedTuwunel(binaries, config, unixSocketPath);
}

String encodeToolToml(Map<String, dynamic> value) {
  final output = StringBuffer();
  String key(String name) =>
      RegExp(r'^[A-Za-z0-9_-]+$').hasMatch(name) ? name : jsonEncode(name);
  String scalar(Object value) => switch (value) {
    String() => jsonEncode(value),
    bool() || num() => '$value',
    List() => '[${value.map((v) => scalar(v as Object)).join(', ')}]',
    _ => throw const ToolFailure('Unsupported fixture configuration value.'),
  };
  void table(Map<String, dynamic> map, String prefix, {bool array = false}) {
    if (prefix.isNotEmpty) output.writeln(array ? '[[$prefix]]' : '[$prefix]');
    for (final entry in map.entries) {
      if (entry.value == null ||
          entry.value is Map ||
          entry.value is List &&
              (entry.value as List).isNotEmpty &&
              (entry.value as List).first is Map) {
        continue;
      }
      output.writeln('${key(entry.key)} = ${scalar(entry.value as Object)}');
    }
    output.writeln();
    for (final entry in map.entries) {
      final path = prefix.isEmpty
          ? key(entry.key)
          : '$prefix.${key(entry.key)}';
      if (entry.value is Map) {
        table(Map<String, dynamic>.from(entry.value as Map), path);
      }
      if (entry.value is List &&
          (entry.value as List).isNotEmpty &&
          (entry.value as List).first is Map) {
        for (final child in entry.value as List) {
          table(Map<String, dynamic>.from(child as Map), path, array: true);
        }
      }
    }
  }

  table(value, '');
  return output.toString();
}

Future<void> main(List<String> arguments) => toolMain(() async {
  if (arguments.any((arg) => !{'--rebuild', '--federation'}.contains(arg))) {
    throw const ToolFailure(
      'Usage: dart tool/setup_tuwunel.dart [--rebuild] [--federation]',
      exitCode: 2,
    );
  }
  // Say so before the build looks for a host nix, which Windows does not have.
  if (Platform.isWindows) {
    throw const ToolFailure(
      'The owned Matrix homeserver is built with Nix and needs macOS or Linux.',
    );
  }
  stdout.writeln(
    (await tuwunelBinaries(
      rebuild: arguments.contains('--rebuild'),
      federationCa: arguments.contains('--federation'),
    )).path,
  );
});
