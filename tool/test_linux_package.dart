import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:test/test.dart';

import 'lib/native_license_sources.dart';
import 'lib/tool_runtime.dart';
import 'package_linux.dart';

const _linuxHostOnly = 'Runs the POSIX install scripts, which target Linux.';

/// A minimal 64-bit little-endian ELF image for [machine].
Uint8List elf({int machine = 62, int type = 3}) {
  final bytes = Uint8List(256), data = ByteData(256);
  bytes.setAll(0, [0x7f, 0x45, 0x4c, 0x46, 2, 1, 1]);
  data.setUint16(16, type, Endian.little);
  data.setUint16(18, machine, Endian.little);
  data.setUint32(20, 1, Endian.little);
  data.setUint64(32, 64, Endian.little);
  data.setUint16(52, 64, Endian.little);
  data.setUint16(54, 56, Endian.little);
  data.setUint16(56, 1, Endian.little);
  data.setUint32(64, 1, Endian.little); // PT_LOAD
  data.setUint32(68, 5, Endian.little); // readable + executable
  data.setUint64(72, 128, Endian.little);
  data.setUint64(96, 128, Endian.little);
  data.setUint64(104, 128, Endian.little);
  bytes.setRange(16, bytes.length, data.buffer.asUint8List(), 16);
  return bytes;
}

void main() {
  const linuxBundle = {
    'windows': Skip(
      'Requires Unix executable modes on the Linux bundle fixture.',
    ),
  };

  test('Linux bundle paths reject traversal and control characters', () {
    for (final path in ['lib/libapp.so', 'data/flutter_assets/a b.png']) {
      validateLinuxBundlePath(path);
    }
    for (final path in [
      '',
      '/bloat',
      'lib/../bloat',
      'a//b',
      './bloat',
      'a\nb',
      r'a\b',
    ]) {
      expect(
        () => validateLinuxBundlePath(path),
        throwsA(isA<LinuxPackageFailure>()),
        reason: path,
      );
    }
  });

  test('ELF machines are read only from 64-bit little-endian images', () {
    expect(linuxElfMachine(elf()), 62);
    expect(linuxElfMachine(elf(machine: 183)), 183);
    expect(
      linuxElfMachine(Uint8List.fromList(utf8.encode('#!/bin/sh\n' * 8))),
      isNull,
    );
    final big = elf()..[5] = 2;
    expect(() => linuxElfMachine(big), throwsA(isA<LinuxPackageFailure>()));
  });

  group('bundle audit and package', () {
    late Directory root, bundle, repositoryRoot;
    late Map<String, dynamic> lock, inventory;
    final core = elf()..[200] = 7;

    Future<void> write(
      String relative,
      List<int> bytes, {
      int mode = 420,
    }) async {
      final file = File('${bundle.path}/$relative');
      await file.parent.create(recursive: true);
      await file.writeAsBytes(bytes);
      await Process.run('chmod', [mode.toRadixString(8), file.path]);
    }

    Future<void> publishLicenses() async {
      await File('${repositoryRoot.path}/licenses/native/inventory.json')
          .create(recursive: true)
          .then((file) => file.writeAsString(jsonEncode(inventory)));
      final sources = Archive()
        ..addFile(ArchiveFile.string('inventory.json', jsonEncode(inventory)))
        ..addFile(
          ArchiveFile.string('README.txt', 'Synthetic source fixture.'),
        );
      final artifacts = {
        'notices.json': utf8.encode(
          jsonEncode({
            'schema': 2,
            'targets': inventory['targets'],
            'cargo_lock_sha256': inventory['cargo_lock_sha256'],
            'licenses': [
              {
                'packages': ['synthetic 1.0'],
                'text': 'Synthetic license.',
              },
            ],
          }),
        ),
        'mpl-sources.zip': ZipEncoder().encode(sources),
      };
      for (final entry in artifacts.entries) {
        final generated = File(
          '${repositoryRoot.path}/apps/bloat/assets/licenses/${entry.key}',
        );
        await generated.parent.create(recursive: true);
        await generated.writeAsBytes(entry.value);
        await write(
          'data/flutter_assets/assets/licenses/${entry.key}',
          entry.value,
        );
      }
    }

    Future<Map<String, Object>> audit([String architecture = 'x86_64']) =>
        auditLinuxBundle(
          bundle,
          architecture,
          lock,
          repositoryRoot: repositoryRoot,
        );

    Matcher fails(String message) => throwsA(
      isA<LinuxPackageFailure>().having(
        (e) => e.message,
        'message',
        contains(message),
      ),
    );

    setUp(() async {
      root = await Directory.systemTemp.createTemp('bloat-linux-package-test-');
      bundle = await Directory('${root.path}/bundle').create();
      repositoryRoot = await Directory('${root.path}/repository').create();
      final cargoLock = File(
        '${repositoryRoot.path}/packages/bloat_matrix/rust/Cargo.lock',
      );
      await cargoLock.parent.create(recursive: true);
      await cargoLock.writeAsString('Synthetic Cargo.lock fixture.\n');
      inventory = {
        'schema': 2,
        'checkout_inputs_sha256': {
          for (final path in nativeLicenseCheckoutInputs) path: null,
        },
        'targets': ['aarch64-unknown-linux-gnu', 'x86_64-unknown-linux-gnu'],
        'cargo_lock_sha256': sha256
            .convert(await cargoLock.readAsBytes())
            .toString(),
        'packages': <Object>[],
      };
      await write('bloat', elf(), mode: 493);
      await write('lib/libflutter_linux_gtk.so', elf());
      await write('lib/libapp.so', elf());
      await write('lib/libbloat_core.so', core);
      await write('data/icudtl.dat', [1]);
      await write('data/flutter_assets/AssetManifest.bin', [1]);
      final linux = '${repoRoot.path}/apps/bloat/linux';
      await write(
        linuxDesktopEntry,
        await File('$linux/dev.slopbot.bloat.desktop').readAsBytes(),
      );
      await write(
        linuxMetainfo,
        await File('$linux/dev.slopbot.bloat.metainfo.xml').readAsBytes(),
      );
      for (final size in linuxIconSizes) {
        await write(
          'share/icons/hicolor/${size}x$size/apps/dev.slopbot.bloat.png',
          [size],
        );
      }
      lock = {
        'release': 'synthetic',
        'files': {
          'x86_64-unknown-linux-gnu/libbloat_core.so': sha256
              .convert(core)
              .toString(),
        },
      };
      await publishLicenses();
    });
    tearDown(() => root.delete(recursive: true));

    test('accepts an audited x86_64 release bundle', () async {
      final report = await audit();
      final files = report['files'] as Map;
      expect((files['bloat'] as Map)['mode'], 493);
      expect(files, contains('lib/libbloat_core.so'));
      expect(report['fixture_entrypoints_absent'], isTrue);
    }, onPlatform: linuxBundle);

    test('rejects a bundle that is not the audited release', () async {
      await write('lib/libbloat_core.so', elf()..[201] = 9);
      await expectLater(audit(), fails('differs from dnix.lock'));
      await write('lib/libbloat_core.so', core);
      await expectLater(audit('arm64'), fails('no reference for this CPU'));
      lock['files']['aarch64-unknown-linux-gnu/libbloat_core.so'] = sha256
          .convert(core)
          .toString();
      await expectLater(audit('arm64'), fails('Mixed architecture'));
      await write(
        'lib/libapp.so',
        utf8.encode('BLOAT_TEST_SERVER').toList()..insertAll(0, elf()),
      );
      await expectLater(audit(), fails('fixture entry point'));
      await write('lib/libapp.so', elf());
      await write('data/flutter_assets/kernel_blob.bin', [1]);
      await expectLater(audit(), fails('Release build'));
    });

    test('rejects incomplete or unsafe bundles', () async {
      await File(
        '${bundle.path}/share/icons/hicolor/64x64/apps/dev.slopbot.bloat.png',
      ).delete();
      await expectLater(audit(), fails('missing share/icons/hicolor/64x64'));
      await write('share/icons/hicolor/64x64/apps/dev.slopbot.bloat.png', [1]);
      await Process.run('chmod', ['644', '${bundle.path}/bloat']);
      await expectLater(audit(), fails('not executable'));
      await Process.run('chmod', ['755', '${bundle.path}/bloat']);
      await write(
        linuxDesktopEntry,
        utf8.encode('[Desktop Entry]\nExec=bloat\n'),
      );
      await expectLater(audit(), fails('does not route browser sign-in'));
      final linux = '${repoRoot.path}/apps/bloat/linux';
      // Launchers that only run Exec could not start an entry without it.
      final source = await File('$linux/dev.slopbot.bloat.desktop')
          .readAsString();
      await write(
        linuxDesktopEntry,
        utf8.encode(source.replaceFirst('Exec=bloat %u\n', '')),
      );
      await expectLater(audit(), fails('does not route browser sign-in'));
      await write(
        linuxDesktopEntry,
        await File('$linux/dev.slopbot.bloat.desktop').readAsBytes(),
      );
      await Link('${bundle.path}/lib/link.so').create('libapp.so');
      await expectLater(audit(), fails('links are not permitted'));
      await Link('${bundle.path}/lib/link.so').delete();
      if (!Platform.isWindows) {
        final pipe = File('${bundle.path}/lib/pipe');
        expect((await Process.run('mkfifo', [pipe.path])).exitCode, 0);
        await expectLater(audit(), fails('Only regular files'));
        await pipe.delete();
      }
      await write('lib/plugin.so', utf8.encode('not an image'));
      await expectLater(audit(), fails('lib/plugin.so is not an ELF image'));
    }, onPlatform: linuxBundle);

    test('rejects stale native license assets', () async {
      await write(
        'data/flutter_assets/assets/licenses/notices.json',
        utf8.encode('{}'),
      );
      await expectLater(audit(), fails('Rebuild the application'));
    }, onPlatform: linuxBundle);

    test(
      'packages audited bytes reproducibly with checksums and installers',
      () async {
        Future<List<int>> package(String name) async {
          final output = Directory('${root.path}/$name');
          await createLinuxPackage(
            bundle: bundle,
            architecture: 'x86_64',
            lock: lock,
            repositoryRoot: repositoryRoot,
            installer: Directory('${repoRoot.path}/tool/linux'),
            output: output,
          );
          return File('${output.path}/bloat-linux-x86_64.tar.gz').readAsBytes();
        }

        final first = await package('first'), second = await package('second');
        expect(first, second);
        final archive = TarDecoder().decodeBytes(
          GZipDecoder().decodeBytes(first),
        );
        final entries = {for (final file in archive.files) file.name: file};
        expect(entries['bloat-linux-x86_64/bundle/bloat']!.mode & 0x1ff, 493);
        expect(entries['bloat-linux-x86_64/install.sh']!.mode & 0x1ff, 493);
        final sums = utf8.decode(
          entries['bloat-linux-x86_64/SHA256SUMS']!.content as List<int>,
        );
        expect(
          sums,
          contains('${sha256.convert(core)}  bundle/lib/libbloat_core.so\n'),
        );
        expect(entries, contains('bloat-linux-x86_64/bloat-install.json'));
        await expectLater(
          createLinuxPackage(
            bundle: bundle,
            architecture: 'x86_64',
            lock: lock,
            repositoryRoot: repositoryRoot,
            installer: Directory('${repoRoot.path}/tool/linux'),
            output: Directory('${root.path}/first'),
          ),
          fails('new output directory'),
        );
      },
      onPlatform: linuxBundle,
    );

    group('install scripts', () {
      late Directory package, home;
      late Map<String, String> environment;
      String share() => '${home.path}/.local/share';
      String app() => '${home.path}/.local/lib/dev.slopbot.bloat';

      Future<ProcessResult> script(
        String name, [
        List<String> arguments = const [],
      ]) => Process.run(
        '${package.path}/$name',
        arguments,
        environment: environment,
      );

      setUp(() async {
        if (!Platform.isLinux) return;
        final output = Directory('${root.path}/output');
        await createLinuxPackage(
          bundle: bundle,
          architecture: 'x86_64',
          lock: lock,
          repositoryRoot: repositoryRoot,
          installer: Directory('${repoRoot.path}/tool/linux'),
          output: output,
        );
        final extracted = await Directory('${root.path}/extracted').create();
        final untar = await Process.run('tar', [
          '-xzf',
          '${output.path}/bloat-linux-x86_64.tar.gz',
          '-C',
          extracted.path,
        ]);
        expect(untar.exitCode, 0, reason: '${untar.stderr}');
        package = Directory('${extracted.path}/bloat-linux-x86_64');
        home = await Directory('${root.path}/home').create();
        environment = {
          'PATH': Platform.environment['PATH'] ?? '/usr/bin:/bin',
          'HOME': home.path,
          'XDG_DATA_HOME': '${home.path}/.local/share',
          'XDG_CONFIG_HOME': '${home.path}/.config',
          'XDG_DATA_DIRS': '/usr/local/share:/usr/share',
          // Never reach the user's session bus from gio.
          'DBUS_SESSION_BUS_ADDRESS': 'unix:path=/nonexistent/bloat-test-bus',
        };
      });

      test('install and uninstall preserve a foreign launcher link', () async {
        if (!Platform.isLinux) {
          markTestSkipped(_linuxHostOnly);
          return;
        }
        final launcher = Link('${home.path}/.local/bin/bloat');
        await launcher.parent.create(recursive: true);
        await launcher.create('../my-launcher');
        final installed = await script('install.sh');
        expect(installed.exitCode, 0, reason: '${installed.stderr}');
        expect(installed.stderr, contains('left unchanged'));
        expect(await launcher.target(), '../my-launcher');
        final removed = await script('uninstall.sh');
        expect(removed.exitCode, 0, reason: '${removed.stderr}');
        expect(await launcher.target(), '../my-launcher');
      });
      test('installs, reinstalls and uninstalls for one user', () async {
        if (!Platform.isLinux) {
          markTestSkipped(_linuxHostOnly);
          return;
        }
        final installed = await script('install.sh');
        expect(installed.exitCode, 0, reason: '${installed.stderr}');
        expect(File('${app()}/lib/libbloat_core.so').readAsBytesSync(), core);
        expect(
          Link('${home.path}/.local/bin/bloat').targetSync(),
          '${app()}/bloat',
        );
        final entry = File('${share()}/applications/dev.slopbot.bloat.desktop')
            .readAsStringSync();
        expect(entry, contains('DBusActivatable=true\n'));
        expect(entry.split('\n').where((line) => line.startsWith('Exec=')), [
          'Exec=${app()}/bloat %u',
        ]);
        expect(entry, contains('\nTryExec=${app()}/bloat\n'));
        final service = File(
          '${share()}/dbus-1/services/dev.slopbot.bloat.service',
        );
        expect(service.readAsStringSync(), contains('Exec=${app()}/bloat\n'));
        expect(
          entry,
          contains('MimeType=x-scheme-handler/dev.slopbot.bloat;\n'),
        );
        for (final size in linuxIconSizes) {
          expect(
            File(
              '${share()}/icons/hicolor/${size}x$size/apps/dev.slopbot.bloat.png',
            ).existsSync(),
            isTrue,
          );
        }
        expect(
          File('${share()}/metainfo/dev.slopbot.bloat.metainfo.xml')
              .existsSync(),
          isTrue,
        );
        final validator = await Process.run('which', ['desktop-file-validate']);
        if (validator.exitCode == 0) {
          final valid = await Process.run('desktop-file-validate', [
            '${share()}/applications/dev.slopbot.bloat.desktop',
          ]);
          expect(valid.exitCode, 0, reason: '${valid.stdout}${valid.stderr}');
        }
        final mimeapps = File('${home.path}/.config/mimeapps.list');
        if ((await Process.run('which', ['gio'])).exitCode == 0) {
          expect(
            mimeapps.readAsStringSync(),
            contains(
              'x-scheme-handler/dev.slopbot.bloat=dev.slopbot.bloat.desktop',
            ),
          );
        }
        // Account data is never part of the installation.
        final account = File('${share()}/dev.slopbot.bloat/accounts.fixture');
        await account.create(recursive: true);
        final again = await script('install.sh');
        expect(again.exitCode, 0, reason: '${again.stderr}');
        expect(
          Directory('${home.path}/.local/lib').listSync().map((e) => e.path),
          [app()],
        );
        if (mimeapps.existsSync()) {
          await mimeapps.writeAsString(
            '[Default Applications]\n'
            'x-scheme-handler/dev.slopbot.bloat=other.desktop;dev.slopbot.bloat.desktop;\n'
            '[Added Associations]\n'
            'x-scheme-handler/dev.slopbot.bloat=dev.slopbot.bloat.desktop;\n',
          );
        }

        final removed = await script('uninstall.sh');
        expect(removed.exitCode, 0, reason: '${removed.stderr}');
        expect(Directory(app()).existsSync(), isFalse);
        expect(service.existsSync(), isFalse);
        expect(Link('${home.path}/.local/bin/bloat').existsSync(), isFalse);
        expect(
          File('${share()}/applications/dev.slopbot.bloat.desktop')
              .existsSync(),
          isFalse,
        );
        expect(
          File('${share()}/icons/hicolor/256x256/apps/dev.slopbot.bloat.png')
              .existsSync(),
          isFalse,
        );
        expect(
          File('${share()}/metainfo/dev.slopbot.bloat.metainfo.xml')
              .existsSync(),
          isFalse,
        );
        if (mimeapps.existsSync()) {
          expect(mimeapps.readAsStringSync(), contains('=other.desktop;'));
          expect(
            mimeapps.readAsStringSync(),
            isNot(contains('dev.slopbot.bloat.desktop')),
          );
        }
        expect(account.existsSync(), isTrue);
      });

      test('asks the session bus to reload, best effort', () async {
        if (!Platform.isLinux) {
          markTestSkipped(_linuxHostOnly);
          return;
        }
        // Each stub records whether the service file existed when it ran,
        // writes output the installer must discard, and fails when its name
        // is listed in BLOAT_TEST_FAIL.
        final shim = await Directory('${root.path}/bus-shim').create();
        final log = File('${root.path}/bus.log');
        for (final name in ['gdbus', 'busctl', 'dbus-send']) {
          final stub = File('${shim.path}/$name')
            ..writeAsStringSync(
              '#!/bin/sh\n'
              r'service=$XDG_DATA_HOME/dbus-1/services/dev.slopbot.bloat.service'
              '\n'
              r'[ -f "$service" ] && state=service || state=missing'
              '\n'
              r'''printf '%s %s %s\n' "${0##*/}" "$state" "$*" >> "$BLOAT_TEST_BUS_LOG"'''
              '\n'
              'echo bus-noise; echo bus-noise >&2\n'
              r'case " $BLOAT_TEST_FAIL " in *" ${0##*/} "*) exit 1 ;; esac'
              '\n',
            );
          await Process.run('chmod', ['755', stub.path]);
        }
        environment['PATH'] = '${shim.path}:${environment['PATH']}';
        environment['BLOAT_TEST_BUS_LOG'] = log.path;
        const gdbus =
            'gdbus service call --session --timeout 5 --dest org.freedesktop.DBus '
            '--object-path /org/freedesktop/DBus '
            '--method org.freedesktop.DBus.ReloadConfig';
        const busctl =
            'busctl service --user --timeout=5 call org.freedesktop.DBus '
            '/org/freedesktop/DBus org.freedesktop.DBus ReloadConfig';
        const dbusSend =
            'dbus-send service --session --print-reply --reply-timeout=5000 '
            '--dest=org.freedesktop.DBus /org/freedesktop/DBus '
            'org.freedesktop.DBus.ReloadConfig';
        Future<List<String>> install(String failing) async {
          environment['BLOAT_TEST_FAIL'] = failing;
          if (log.existsSync()) log.deleteSync();
          final result = await script('install.sh');
          expect(result.exitCode, 0, reason: '${result.stderr}');
          expect('${result.stdout}${result.stderr}', isNot(contains('noise')));
          expect('${result.stdout}', contains('Installed Bloat'));
          return log.existsSync() ? log.readAsLinesSync() : const [];
        }

        // A first install reloads once the service file is in place.
        expect(await install(''), [gdbus]);
        expect(await install('gdbus'), [gdbus, busctl]);
        expect(await install('gdbus busctl'), [gdbus, busctl, dbusSend]);
        // A bus that refuses every client does not fail the installation.
        expect(await install('gdbus busctl dbus-send'), [
          gdbus,
          busctl,
          dbusSend,
        ]);
        // Without a session bus nothing is called, so none is autolaunched.
        final runtime = await Directory('${root.path}/runtime').create();
        environment['DBUS_SESSION_BUS_ADDRESS'] = '';
        environment['XDG_RUNTIME_DIR'] = runtime.path;
        expect(await install(''), isEmpty);
        // systemd's user bus socket is enough without the address variable.
        final bus = await ServerSocket.bind(
          InternetAddress(
            '${runtime.path}/bus',
            type: InternetAddressType.unix,
          ),
          0,
        );
        try {
          expect(await install(''), [gdbus]);
        } finally {
          await bus.close();
        }
      });

      test('refuses a modified package or a running Bloat', () async {
        if (!Platform.isLinux) {
          markTestSkipped(_linuxHostOnly);
          return;
        }
        final installed = await script('install.sh');
        expect(installed.exitCode, 0, reason: '${installed.stderr}');
        final lease = File('${share()}/dev.slopbot.bloat/instance.lock')
          ..createSync(recursive: true);
        final holder = await Process.start('sh', [
          '-ec',
          r'exec 9<"$1"; flock -xn 9; echo locked; read -r release',
          'lease-holder',
          lease.path,
        ]);
        try {
          expect(
            await holder.stdout
                .transform(utf8.decoder)
                .transform(const LineSplitter())
                .first,
            'locked',
          );
          for (final name in ['install.sh', 'uninstall.sh']) {
            final refused = await script(name);
            expect(refused.exitCode, isNot(0));
            expect('${refused.stderr}', contains('Bloat is running'));
          }
        } finally {
          holder.stdin.writeln('release');
          await holder.stdin.close();
          await holder.exitCode;
        }
        expect(Directory(app()).existsSync(), isTrue);
        final extra = File('${package.path}/bundle/unlisted.txt')
          ..writeAsStringSync('fixture');
        expect((await script('install.sh')).exitCode, isNot(0));
        expect(File('${app()}/unlisted.txt').existsSync(), isFalse);
        extra.deleteSync();
        final empty = await Directory('${package.path}/bundle/unlisted-dir')
            .create();
        expect((await script('install.sh')).exitCode, isNot(0));
        await empty.delete();
        final link = Link('${package.path}/bundle/unlisted-link');
        await link.create('bloat');
        expect((await script('install.sh')).exitCode, isNot(0));
        await link.delete();

        // Inject an ordinary promotion failure and verify the old tree survives.
        final sentinel = File('${app()}/previous-install')
          ..writeAsStringSync('old');
        final shim = await Directory('${root.path}/shim').create();
        final move = File('${shim.path}/mv')
          ..writeAsStringSync(
            '#!/bin/sh\n'
            r'case "$2" in */.bloat-install.*/bundle) exit 1 ;; esac'
            '\n'
            r'exec /bin/mv "$@"'
            '\n',
          );
        await Process.run('chmod', ['755', move.path]);
        final path = environment['PATH']!;
        environment['PATH'] = '${shim.path}:$path';
        expect((await script('install.sh')).exitCode, isNot(0));
        environment['PATH'] = path;
        expect(sentinel.readAsStringSync(), 'old');
        final desktop = File(
          '${share()}/applications/dev.slopbot.bloat.desktop',
        )..writeAsStringSync('previous desktop entry');
        final service = File(
          '${share()}/dbus-1/services/dev.slopbot.bloat.service',
        );
        final oldService = service.readAsStringSync();
        await move.writeAsString(
          '#!/bin/sh\n'
          r'case "$2:$3" in */next:*/metainfo/*) exit 1 ;; esac'
          '\n'
          r'exec /bin/mv "$@"'
          '\n',
        );
        environment['PATH'] = '${shim.path}:$path';
        expect((await script('install.sh')).exitCode, isNot(0));
        environment['PATH'] = path;
        expect(sentinel.readAsStringSync(), 'old');
        expect(desktop.readAsStringSync(), 'previous desktop entry');
        expect(service.readAsStringSync(), oldService);
        await File('${package.path}/bundle/lib/libbloat_core.so')
            .writeAsBytes([1, 2, 3]);
        final tampered = await script('install.sh');
        expect(tampered.exitCode, isNot(0));
        expect('${tampered.stderr}', contains('incomplete or was modified'));
        expect(File('${app()}/lib/libbloat_core.so').readAsBytesSync(), core);
        final relative = await script('install.sh', ['--prefix', 'relative']);
        expect('${relative.stderr}', contains('absolute path'));
        final quoted = await script('install.sh', [
          '--prefix',
          '${home.path}/a "b"',
        ]);
        expect('${quoted.stderr}', contains('may contain only'));
      });
    });
  });
}
