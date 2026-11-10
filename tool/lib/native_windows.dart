import 'dart:io';

const nativeWindowsBuildSetting = 'FLUTTER_XCODE_BLOAT_MULTI_WINDOW';

String? _flutterTarget(List<String> arguments) {
  String? target;
  for (var i = 0; i < arguments.length; i++) {
    final value = arguments[i];
    if (const {
      '--dart-define',
      '-D',
      '--dart-define-from-file',
      '--flavor',
      '--build-name',
      '--build-number',
      '-d',
      '--device-id',
      '--driver',
      '--route',
      '--use-application-binary',
      '--local-engine',
      '--local-engine-src-path',
      '--local-engine-host',
      '--target-platform',
    }.contains(value)) {
      if (i + 1 < arguments.length) i++;
      continue;
    }
    if (value.startsWith('--target=')) target = value.substring(9);
    if ((value == '--target' || value == '-t') && i + 1 < arguments.length) {
      target = arguments[++i];
    }
    if (value.startsWith('-t') && value.length > 2) {
      target = value.substring(2);
    }
    if (!value.startsWith('-') && value.endsWith('.dart')) target ??= value;
  }
  return target?.replaceAll('\\', '/');
}

/// Default Flutter startup and the app's explicit main entrypoint own windows;
/// dev/integration entrypoints retain implicit startup unless they opt in.
bool flutterTargetsMain(List<String> arguments) {
  final target = _flutterTarget(arguments);
  return target == null ||
      target == 'lib/main.dart' ||
      target.endsWith('/lib/main.dart');
}

/// Flutter forwards FLUTTER_XCODE_* values to xcodebuild before launching its
/// own test/drive/run artifacts. These fixture entrypoints still use runApp's
/// implicit view; the normal application uses the shared-engine window owner.
Map<String, String>? nativeWindowBuildEnvironment(
  List<String> command,
  Map<String, String>? environment,
) {
  if (command.length < 2 || command.first != 'flutter') return environment;
  final operation = command[1];
  if (!{'test', 'drive', 'run', 'build'}.contains(operation)) {
    return environment;
  }
  var macos =
      operation == 'build' && command.length > 2 && command[2] == 'macos';
  for (var i = 2; i < command.length; i++) {
    if (command[i] == '--device-id=macos' ||
        command[i] == '-d=macos' ||
        command[i] == '-dmacos') {
      macos = true;
    }
    if ((command[i] == '-d' || command[i] == '--device-id') &&
        i + 1 < command.length &&
        command[i + 1] == 'macos') {
      macos = true;
    }
  }
  if (!macos) return environment;
  final fixture =
      operation == 'test' ||
      operation == 'drive' ||
      !flutterTargetsMain(command);
  if (!fixture) return environment;
  final values = {...(environment ?? Platform.environment)};
  values.putIfAbsent(nativeWindowsBuildSetting, () => 'NO');
  // A configured development identity belongs to normal app builds. Synthetic
  // targets stay ad hoc even when the local Xcode include selects that signer.
  values['BLOAT_CODE_SIGN_IDENTITY'] = '-';
  values['FLUTTER_XCODE_BLOAT_LOCAL_SIGNING_IDENTITY'] = '-';
  values['FLUTTER_XCODE_CODE_SIGN_IDENTITY'] = '-';
  return values;
}
