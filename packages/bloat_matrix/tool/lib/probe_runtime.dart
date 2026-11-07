// Private-pipe mechanics for package probes. Scenario policy stays in callers.
import 'dart:convert';
import 'dart:io';

import 'package:bloat_matrix/bloat_matrix.dart' show CoreError;

Stream<String> probeInputLines() =>
    stdin.transform(utf8.decoder).transform(const LineSplitter());

Future<Map<String, dynamic>> readProbeConfiguration() async =>
    jsonDecode(await probeInputLines().first) as Map<String, dynamic>;

void writeProbeRecord(String recordKey, Map<String, Object?> fields) =>
    stdout.writeln(jsonEncode({recordKey: true, ...fields}));

// Native error messages may contain account or request data. Report only kinds.
String probeErrorCategory(Object error) =>
    error is CoreError ? error.kind.name : error.runtimeType.toString();

Future<void> waitForProbe(
  bool Function() ready, {
  required Duration timeout,
  required Duration interval,
  required bool Function() failed,
  required Object Function() failure,
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!ready()) {
    if (failed() || DateTime.now().isAfter(deadline)) throw failure();
    await Future<void>.delayed(interval);
  }
}
