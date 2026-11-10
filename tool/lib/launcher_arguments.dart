import 'dart:io';

import 'package:args/args.dart';
import 'package:path/path.dart' as path;

import 'tool_runtime.dart';

/// Options supported by the verified macOS launcher. Reject unknown options
/// before building: a later `run --use-application-binary` cannot apply build
/// settings that were omitted from the prebuild.
ArgParser macosLauncherParser() {
  final parser = ArgParser()
    ..addFlag('help', abbr: 'h', negatable: false)
    ..addFlag('verbose', abbr: 'v', negatable: false)
    ..addOption('device-id', abbr: 'd', defaultsTo: 'macos')
    ..addOption('target', abbr: 't')
    ..addMultiOption(
      'dart-define',
      abbr: 'D',
      aliases: ['DartDefines'],
      splitCommas: false,
    )
    ..addMultiOption('dart-define-from-file', splitCommas: false)
    ..addMultiOption('dart-entrypoint-args', abbr: 'a', splitCommas: false);
  for (final mode in ['debug', 'profile', 'release']) {
    parser.addFlag(mode, negatable: false);
  }
  for (final name in _buildOptions) {
    parser.addOption(name);
  }
  for (final name in _buildFlags) {
    parser.addFlag(name);
  }
  for (final name in [
    'route',
    'device-timeout',
    'device-connection',
    'vmservice-out-file',
    'device-vmservice-port',
    'host-vmservice-port',
    'dds-port',
    'dart-flags',
    'trace-to-file',
  ]) {
    parser.addOption(name);
  }
  for (final name in [
    'hot',
    'start-paused',
    'dds',
    'cache-startup-profile',
    'enable-dart-profiling',
  ]) {
    parser.addFlag(name);
  }
  for (final name in [
    'trace-startup',
    'trace-systrace',
    'trace-skia',
    'verbose-system-logs',
    'purge-persistent-cache',
    'disable-service-auth-codes',
    'disable-service-origin-check',
    'endless-trace-buffer',
    'profile-startup',
  ]) {
    parser.addFlag(name, negatable: false);
  }
  return parser;
}

const _buildOptions = ['flavor'];
const _buildFlags = ['pub', 'track-widget-creation'];

class MacosLaunchArguments {
  MacosLaunchArguments._({
    required this.device,
    required this.mode,
    required this.target,
    required this.buildArguments,
    required this.runArguments,
    required this.help,
  });

  factory MacosLaunchArguments.parse(List<String> arguments) {
    final ArgResults parsed;
    try {
      parsed = macosLauncherParser().parse(arguments);
    } on FormatException catch (error) {
      throw ToolFailure(
        'Unsupported or invalid macOS launcher arguments: ${error.message}\n'
        'Use tool/run.sh --help for supported options.',
      );
    }
    final modes = [
      for (final mode in ['debug', 'profile', 'release'])
        if (parsed.flag(mode)) mode,
    ];
    if (modes.length > 1) {
      throw const ToolFailure(
        'Select only one of --debug, --profile or --release.',
      );
    }
    final device = parsed.option('device-id')!.toLowerCase();
    if (device.startsWith('=') ||
        {'', 'all', 'm', 'ma', 'mac', 'maco'}.contains(device)) {
      throw const ToolFailure(
        'Select one device; use -d macos for the source-built, verified macOS application.',
      );
    }
    // Match Flutter: an explicit target wins over positional arguments in
    // either order; otherwise the first positional value is the entrypoint.
    final target =
        parsed.option('target') ??
        (parsed.rest.isEmpty ? 'lib/main.dart' : parsed.rest.first);
    if (target.isEmpty) {
      throw const ToolFailure('The application target must not be empty.');
    }
    final build = <String>[
      '--target=$target',
      for (final name in ['dart-define', 'dart-define-from-file'])
        for (final value in parsed.multiOption(name)) '--$name=$value',
      for (final name in _buildOptions)
        if (parsed.wasParsed(name)) '--$name=${parsed.option(name)}',
      for (final name in _buildFlags)
        if (parsed.wasParsed(name)) '--${parsed.flag(name) ? '' : 'no-'}$name',
      if (parsed.flag('verbose')) '--verbose',
    ];
    return MacosLaunchArguments._(
      device: device,
      mode: modes.isEmpty ? 'debug' : modes.single,
      target: target,
      buildArguments: List.unmodifiable(build),
      runArguments: List.unmodifiable([
        if (!parsed.wasParsed('device-id')) '--device-id=macos',
        ...arguments,
      ]),
      help: parsed.flag('help'),
    );
  }

  final String mode;
  final String device;
  final String target;
  final List<String> buildArguments;
  final List<String> runArguments;
  final bool help;

  bool targetsMain(Directory application) => path.equals(
    path.normalize(path.join(application.absolute.path, target)),
    path.normalize(path.join(application.absolute.path, 'lib/main.dart')),
  );
}
