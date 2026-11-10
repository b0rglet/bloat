import 'dart:io';

import 'lib/build_tools.dart';
import 'lib/launcher_arguments.dart';
import 'lib/macos_artifact.dart';

Future<int> launchMacos(
  MacosLaunchArguments arguments, {
  BuildTools? tools,
}) async {
  tools ??= BuildTools();
  final context = tools;
  return context.locked(() async {
    final application = Directory('${context.root.path}/apps/bloat');
    final app = await buildMacosArtifact(
      context,
      mode: arguments.mode,
      kind: arguments.targetsMain(application)
          ? MacosArtifactKind.application
          : MacosArtifactKind.fixture,
      arguments: arguments.buildArguments,
    );
    return context.launch([
      'flutter',
      '--suppress-analytics',
      'run',
      '--use-application-binary',
      app,
      ...arguments.runArguments,
    ], cwd: application);
  });
}

Future<int> desktopBuild(List<String> arguments, {BuildTools? tools}) async {
  final parsed = MacosLaunchArguments.parse(arguments);
  if (parsed.help) {
    stdout.writeln(
      'Usage: dart tool/desktop_build.dart [supported Flutter run arguments]\n'
      '${macosLauncherParser().usage}',
    );
    return 0;
  }
  if (parsed.device != 'macos') {
    final context = tools ?? BuildTools();
    return context.launch([
      'flutter',
      '--suppress-analytics',
      'run',
      ...parsed.runArguments,
    ], cwd: Directory('${context.root.path}/apps/bloat'));
  }
  return launchMacos(parsed, tools: tools);
}

Future<void> main(List<String> arguments) async {
  final status = await reportTool(() async {
    exitCode = await desktopBuild(arguments);
  });
  if (status != 0) exitCode = status;
}
