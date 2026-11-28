// Runs a command in a private D-Bus session with a disposable Secret Service.
//
// The session bus has no service directories, so nothing can be activated on
// it: no second keyring daemon, portal or gvfs instance can start with the
// user's data. XDG_DATA_HOME and XDG_RUNTIME_DIR point at a temporary
// directory, so the keyring daemon cannot load or reach the user's keyring.
// The user's display stays reachable for GUI tests. --prompter additionally
// allows activating only the desktop's keyring prompter, so an unlock request
// shows a real prompt that stays pending until answered. --gvfs starts a
// private GVfs daemon on the bus, as a GNOME session has; GIO then handles
// URIs as it does on that desktop (for example rewriting "scheme:/path" as
// "scheme:///path"). --service FILE adds a test's own D-Bus service file, so
// the bus can start that service on demand (repeatable).
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';

import 'lib/managed_process.dart';
import 'lib/tool_runtime.dart';

const _usage =
    'Usage: dart tool/linux_private_session.dart [--locked] [--prompter] [--no-keyring] [--gvfs] [--service FILE]... -- command [arguments...]';
const _prompters = [
  'org.gnome.keyring.SystemPrompter.service',
  'org.gnome.keyring.PrivatePrompter.service',
];

Future<void> main(List<String> arguments) => toolMain(() async {
  final parser = ArgParser()
    ..addFlag('locked', negatable: false, help: 'Lock the disposable keyring.')
    ..addFlag('no-keyring', negatable: false, help: 'Start no Secret Service.')
    ..addMultiOption(
      'service',
      help: 'A D-Bus .service file the private bus may activate.',
    )
    ..addFlag(
      'gvfs',
      negatable: false,
      help: 'Start a private GVfs daemon, as a GNOME session has.',
    )
    ..addFlag(
      'prompter',
      negatable: false,
      help: 'Allow the desktop keyring prompter to show unlock prompts.',
    )
    ..addFlag('help', abbr: 'h', negatable: false);
  final ArgResults args;
  try {
    args = parser.parse(arguments);
  } on FormatException catch (error) {
    throw ToolFailure('${error.message}\n$_usage', exitCode: 2);
  }
  if (args['help'] as bool) {
    stdout.writeln('$_usage\n${parser.usage}');
    return;
  }
  final command = args.rest;
  final locked = args['locked'] as bool,
      prompter = args['prompter'] as bool,
      keyring = !(args['no-keyring'] as bool);
  if (command.isEmpty || ((locked || prompter) && !keyring)) {
    throw ToolFailure(_usage, exitCode: 2);
  }
  if (!Platform.isLinux) {
    throw const ToolFailure('Private Secret Service sessions require Linux.');
  }
  await withPrivateLinuxSession(
    (environment) async {
      final child = await ManagedProcess.start(
        command,
        directory: Directory.current.path,
        groupWrapper: '${repoRoot.path}/tool/lib/process_group.dart',
        environment: environment,
        mode: ProcessStartMode.inheritStdio,
      );
      try {
        exitCode = await child.wait(child.exitCode);
      } finally {
        await child.stop();
      }
    },
    keyring: keyring,
    locked: locked,
    prompter: prompter,
    gvfs: args['gvfs'] as bool,
    services: args['service'] as List<String>,
  );
});

const _login = '/org/freedesktop/secrets/collection/login';

/// Whether gdbus replies show [collection] locked: Secret Service Lock listed
/// exactly that collection and returned no prompt ("/"), and the collection's
/// Locked property now reads true.
bool secretCollectionLocked(
  String collection, {
  required String lockReply,
  required String lockedProperty,
}) {
  final reply = RegExp(r"^\((?:@ao )?\[(.*)\], objectpath '([^']*)'\)$")
      .firstMatch(lockReply.trim());
  return reply != null &&
      reply[1] == "objectpath '$collection'" &&
      reply[2] == '/' &&
      lockedProperty.trim() == '(<true>,)';
}

Future<void> withPrivateLinuxSession(
  Future<void> Function(Map<String, String>) run, {
  bool keyring = true,
  bool locked = false,
  bool prompter = false,
  bool gvfs = false,
  List<String> services = const [],
}) async {
  final session = await _PrivateSession.start(
    keyring: keyring,
    locked: locked,
    prompter: prompter,
    gvfs: gvfs,
    extraServices: services,
  );
  registerToolCleanup(session.close);
  try {
    await run(session.environment);
  } finally {
    await session.close();
  }
}

final class _PrivateSession {
  _PrivateSession._(
    this.root,
    this.environment,
    this._bus,
    this._keyring,
    this._gvfs,
  );

  final Directory root;
  final Map<String, String> environment;
  final ManagedProcess _bus;
  final ManagedProcess? _keyring;
  final ManagedProcess? _gvfs;
  Future<void>? _closing;

  static Future<_PrivateSession> start({
    required bool keyring,
    required bool locked,
    required bool prompter,
    required bool gvfs,
    List<String> extraServices = const [],
  }) async {
    final root = await Directory.systemTemp.createTemp(
      'bloat-private-session-',
    );
    ManagedProcess? bus, daemon, vfs;
    try {
      final data = Directory('${root.path}/data');
      final runtime = Directory('${root.path}/runtime');
      for (final directory in [root, data, runtime]) {
        await directory.create();
        PosixTools.instance.chmod(directory.path, 0x1c0);
      }
      // Activated services inherit the bus's environment, so the bus starts
      // with the private directories already in place.
      final environment = Map<String, String>.of(Platform.environment)
        ..remove('DBUS_SESSION_BUS_ADDRESS')
        ..remove('GNOME_KEYRING_CONTROL')
        ..remove('SSH_AUTH_SOCK')
        ..['XDG_DATA_HOME'] = data.path
        ..['XDG_RUNTIME_DIR'] = runtime.path;
      // A relative Wayland socket name resolves against XDG_RUNTIME_DIR.
      final wayland = Platform.environment['WAYLAND_DISPLAY'];
      final userRuntime = Platform.environment['XDG_RUNTIME_DIR'];
      if (wayland != null && !wayland.startsWith('/') && userRuntime != null) {
        environment['WAYLAND_DISPLAY'] = '$userRuntime/$wayland';
      }
      final services = Directory('${root.path}/services');
      if (prompter) await _copyPrompters(services);
      for (final path in extraServices) {
        final file = File(path);
        if (!path.endsWith('.service') || !await file.exists()) {
          throw ToolFailure('No D-Bus service file at $path.');
        }
        await services.create();
        await file.copy('${services.path}/${file.uri.pathSegments.last}');
      }
      final config = File('${root.path}/bus.conf');
      await config.writeAsString('''
<!DOCTYPE busconfig PUBLIC "-//freedesktop//DTD D-Bus Bus Configuration 1.0//EN"
 "http://www.freedesktop.org/standards/dbus/1.0/busconfig.dtd">
<busconfig>
  <type>session</type>
  <listen>unix:dir=${runtime.path}</listen>
  <auth>EXTERNAL</auth>
${prompter || extraServices.isNotEmpty ? '  <servicedir>${services.path}</servicedir>\n' : ''}  <policy context="default">
    <allow send_destination="*" eavesdrop="true"/>
    <allow eavesdrop="true"/>
    <allow own="*"/>
  </policy>
</busconfig>
''');
      bus = await ManagedProcess.start(
        [
          'dbus-daemon',
          '--config-file=${config.path}',
          '--nofork',
          '--print-address',
        ],
        directory: root.path,
        groupWrapper: '${repoRoot.path}/tool/lib/process_group.dart',
        environment: environment,
        newSession: false,
      );
      unawaited(bus.process.stderr.drain<void>());
      final address = await bus.wait(
        bus.process.stdout
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .first
            .timeout(const Duration(seconds: 10)),
      );
      if (!address.startsWith('unix:')) {
        throw const ToolFailure('The private session bus did not start.');
      }
      environment['DBUS_SESSION_BUS_ADDRESS'] = address;
      if (keyring) {
        daemon = await ManagedProcess.start(
          [
            'gnome-keyring-daemon',
            '--foreground',
            '--unlock',
            '--components=secrets',
          ],
          directory: root.path,
          groupWrapper: '${repoRoot.path}/tool/lib/process_group.dart',
          environment: environment,
          newSession: false,
        );
        unawaited(daemon.process.stdout.drain<void>());
        unawaited(daemon.process.stderr.drain<void>());
        // A random password that only this process ever sees.
        daemon.process.stdin.add(utf8.encode(secureHex(24)));
        await daemon.process.stdin.close();
        await _waitForKeyring(address, data, daemon);
        if (locked) await _lock(address);
      }
      if (keyring) {
        environment['GNOME_KEYRING_CONTROL'] = '${runtime.path}/keyring';
      }
      if (gvfs) {
        vfs = await ManagedProcess.start(
          [await _gvfsDaemon(), '--no-fuse'],
          directory: root.path,
          groupWrapper: '${repoRoot.path}/tool/lib/process_group.dart',
          environment: environment,
          newSession: false,
        );
        unawaited(vfs.process.stdout.drain<void>());
        unawaited(vfs.process.stderr.drain<void>());
        await _waitForName(address, 'org.gtk.vfs.Daemon', vfs);
      }
      return _PrivateSession._(root, environment, bus, daemon, vfs);
    } catch (_) {
      await vfs?.stop();
      await daemon?.stop();
      await bus?.stop();
      await _remove(root);
      rethrow;
    }
  }

  // Only the prompter's own activation files, from the desktop's data dirs.
  static Future<void> _copyPrompters(Directory services) async {
    await services.create();
    final dirs = (Platform.environment['XDG_DATA_DIRS'] ?? '')
        .split(':')
        .where((dir) => dir.isNotEmpty)
        .toList();
    if (dirs.isEmpty) dirs.addAll(['/usr/local/share', '/usr/share']);
    var found = false;
    for (final name in _prompters) {
      for (final dir in dirs) {
        final source = File('$dir/dbus-1/services/$name');
        if (await source.exists()) {
          await source.copy('${services.path}/$name');
          found = true;
          break;
        }
      }
    }
    if (!found) {
      throw const ToolFailure('No desktop keyring prompter service was found.');
    }
  }

  // The GVfs main daemon's location differs between distributions.
  static Future<String> _gvfsDaemon() async {
    for (final candidate in const [
      '/usr/libexec/gvfsd',
      '/usr/lib/gvfs/gvfsd',
      '/usr/libexec/gvfs/gvfsd',
      '/usr/lib/x86_64-linux-gnu/gvfs/gvfsd',
      '/usr/lib/aarch64-linux-gnu/gvfs/gvfsd',
    ]) {
      if (await File(candidate).exists()) return candidate;
    }
    throw const ToolFailure('--gvfs requires GVfs (gvfsd) to be installed.');
  }

  static Future<void> _waitForName(
    String address,
    String name,
    ManagedProcess daemon,
  ) async {
    final deadline = DateTime.now().add(const Duration(seconds: 15));
    while (DateTime.now().isBefore(deadline)) {
      if (daemon.code != null) {
        throw ToolFailure('The private $name daemon exited.');
      }
      final result = await captureResult([
        'gdbus',
        'call',
        '--address',
        address,
        '--dest',
        'org.freedesktop.DBus',
        '--object-path',
        '/org/freedesktop/DBus',
        '--method',
        'org.freedesktop.DBus.NameHasOwner',
        name,
      ]);
      if (result.exitCode == 0 && (result.stdout as String).contains('true')) {
        return;
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    throw ToolFailure('The private $name daemon did not become ready.');
  }

  // A lock that needed a prompt, or locked nothing, would leave the
  // collection open and a locked-keyring test would pass vacuously.
  static Future<void> _lock(String address) async {
    List<String> call(String path, String method, List<String> arguments) => [
      'gdbus',
      'call',
      '--address',
      address,
      '--dest',
      'org.freedesktop.secrets',
      '--object-path',
      path,
      '--method',
      method,
      ...arguments,
    ];
    final reply = await capture(
      call('/org/freedesktop/secrets', 'org.freedesktop.Secret.Service.Lock', [
        '[objectpath "$_login"]',
      ]),
    );
    final property = await capture(
      call(_login, 'org.freedesktop.DBus.Properties.Get', [
        'org.freedesktop.Secret.Collection',
        'Locked',
      ]),
    );
    if (!secretCollectionLocked(
      _login,
      lockReply: reply,
      lockedProperty: property,
    )) {
      throw ToolFailure(
        'The disposable login keyring did not lock (Lock: $reply; Locked: '
        '$property).',
      );
    }
  }

  static Future<void> _waitForKeyring(
    String address,
    Directory data,
    ManagedProcess daemon,
  ) async {
    final deadline = DateTime.now().add(const Duration(seconds: 15));
    while (DateTime.now().isBefore(deadline)) {
      if (daemon.code != null) {
        throw const ToolFailure('The disposable keyring daemon exited.');
      }
      final result = await captureResult([
        'gdbus',
        'call',
        '--address',
        address,
        '--dest',
        'org.freedesktop.secrets',
        '--object-path',
        '/org/freedesktop/secrets',
        '--method',
        'org.freedesktop.Secret.Service.ReadAlias',
        'default',
      ]);
      if (result.exitCode == 0 &&
          (result.stdout as String).contains('/collection/login') &&
          await File('${data.path}/keyrings/login.keyring').exists()) {
        return;
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    throw const ToolFailure('The disposable keyring did not become ready.');
  }

  Future<void> close() => _closing ??= (() async {
    await _gvfs?.stop();
    await _keyring?.stop();
    await _bus.stop();
    await _remove(root);
  })();

  static Future<void> _remove(Directory root) async {
    for (var attempt = 0; attempt < 50; attempt++) {
      try {
        if (await root.exists()) await root.delete(recursive: true);
        return;
      } on FileSystemException {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }
    throw ToolFailure('Could not remove the private session at ${root.path}.');
  }
}
