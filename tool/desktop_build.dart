import 'dart:io';

import 'lib/build_tools.dart';
import 'lib/macos_artifact.dart';
import 'lib/tool_runtime.dart';

Future<int> launchMacos(
  String mode,
  List<String> buildArguments,
  List<String> runArguments, {
  BuildTools? tools,
}) async {
  if (!{'debug', 'profile', 'release'}.contains(mode)) {
    throw ToolFailure('Unsupported macOS build mode.');
  }
  tools ??= BuildTools();
  final context = tools;
  return context.locked(() async {
    final application = Directory('${context.root.path}/apps/bloat');
    final app = await buildMacosArtifact(
      context,
      mode: mode,
      kind: MacosArtifactKind.application,
      arguments: buildArguments,
    );
    return context.launch([
      'flutter',
      '--suppress-analytics',
      'run',
      '--use-application-binary',
      app,
      ...runArguments,
    ], cwd: application);
  });
}

Future<int> desktopBuild(List<String> arguments, {BuildTools? tools}) async {
  if (arguments.length < 2) {
    throw ToolFailure('Run the verified macOS launcher through tool/run.sh.');
  }
  final count = int.tryParse(arguments[1]);
  if (count == null || count < 0 || count > arguments.length - 2) {
    throw ToolFailure('Invalid macOS build argument count.');
  }
  return launchMacos(
    arguments[0],
    arguments.sublist(2, 2 + count),
    arguments.sublist(2 + count),
    tools: tools,
  );
}

Future<void> main(List<String> arguments) async {
  if (arguments.length == 1 && {'--help', '-h'}.contains(arguments.single)) {
    stdout.writeln(
      'Usage: dart tool/desktop_build.dart MODE BUILD_ARG_COUNT [build arguments] [run arguments]',
    );
    return;
  }
  final status = await reportTool(() async {
    exitCode = await desktopBuild(arguments);
  });
  if (status != 0) exitCode = status;
}
