// Runs real PowerShell/filesystem transactions against disposable payloads.
// No Windows APIs or real application executable are simulated as validated.
import 'dart:io';

Future<void> main(List<String> arguments) async {
  if (arguments.isNotEmpty) {
    stderr.writeln(
      'Usage: dart tool/test_windows_install.dart\nSet BLOAT_POWERSHELL to select a PowerShell runtime.',
    );
    exitCode = 2;
    return;
  }
  final root = Directory.fromUri(Platform.script.resolve('../'));
  final local = File('${root.path}/.tools/powershell/runtime/pwsh');
  final shell =
      Platform.environment['BLOAT_POWERSHELL'] ??
      (Platform.isWindows
          ? 'powershell.exe'
          : local.existsSync()
          ? local.path
          : 'pwsh');
  try {
    final process = await Process.start(
      shell,
      [
        '-NoLogo',
        '-NoProfile',
        '-NonInteractive',
        if (Platform.isWindows) ...['-ExecutionPolicy', 'Bypass'],
        '-File',
        '${root.path}/tool/windows/test_install.ps1',
      ],
      workingDirectory: root.path,
      mode: ProcessStartMode.inheritStdio,
      environment: {
        'POWERSHELL_TELEMETRY_OPTOUT': '1',
        'DOTNET_CLI_TELEMETRY_OPTOUT': '1',
      },
    );
    exitCode = await process.exitCode;
  } on ProcessException {
    stderr.writeln(
      'PowerShell is required. Install it locally or set BLOAT_POWERSHELL to its executable; no tests were run.',
    );
    exitCode = 1;
  }
}
