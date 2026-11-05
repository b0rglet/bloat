import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'desktop_acceptance.dart';
import 'tool_runtime.dart';

class VmDiagnostic {
  VmDiagnostic(this.uri, this.start);
  final Uri uri;
  final Map<String, dynamic> start;
  static Future<VmDiagnostic> wait(
    String log, {
    bool requireStart = true,
    Duration timeout = const Duration(seconds: 240),
  }) async {
    final watch = Stopwatch()..start();
    Uri? uri;
    Map<String, dynamic>? start;
    while (watch.elapsed < timeout) {
      for (final line
          in File(log).existsSync()
              ? File(log).readAsLinesSync()
              : <String>[]) {
        const prefix = 'A Dart VM Service on macOS is available at: ';
        if (line.contains(prefix)) {
          uri = Uri.parse(
            line.substring(line.indexOf(prefix) + prefix.length).trim(),
          );
        }
        if (line.contains('BLOAT_RETENTION_START ')) {
          start = object(jsonDecode(line.split('BLOAT_RETENTION_START ').last));
        }
        if (line.contains('BLOAT_RETENTION_ABORTED ')) {
          throw ToolFailure('The owned probe aborted before inspection.');
        }
        if (line.contains('RuntimeError: Unlock the Mac') ||
            line.contains('Unlock the Mac before')) {
          throw ToolFailure(
            'The desktop is locked; no diagnostic run was started.',
          );
        }
      }
      if (uri != null && (!requireStart || start != null)) {
        requireTool(
          uri.scheme == 'http' && uri.host == '127.0.0.1',
          'Only the owned loopback VM service may be inspected.',
        );
        return VmDiagnostic(uri, start ?? {});
      }
      await Future<void>.delayed(const Duration(seconds: 1));
    }
    throw ToolFailure('The owned retention probe did not start.');
  }

  Future<Map<String, dynamic>> rpc(
    String method, [
    Map<String, Object> parameters = const {},
  ]) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 30)
      ..findProxy = (_) => 'DIRECT';
    try {
      final base = uri.toString().replaceFirst(RegExp(r'/$'), '');
      final endpoint = Uri.parse('$base/$method').replace(
        queryParameters: parameters.map(
          (key, value) => MapEntry(key, '$value'),
        ),
      );
      final request = await client.getUrl(endpoint);
      request.followRedirects = false;
      final response = await request.close().timeout(
        const Duration(seconds: 30),
      );
      requireTool(response.statusCode == 200, 'VM diagnostic request failed.');
      final value = object(
        jsonDecode(
          await response
              .transform(utf8.decoder)
              .join()
              .timeout(const Duration(seconds: 30)),
        ),
      );
      requireTool(!value.containsKey('error'), 'VM diagnostic request failed.');
      return object(value['result']);
    } finally {
      client.close(force: true);
    }
  }

  Future<String> mainIsolate({bool verifyPid = true}) async {
    final vm = await rpc('getVM');
    if (verifyPid && start['pid'] != null) {
      requireTool(
        vm['pid'] == start['pid'],
        'The VM does not belong to the owned probe.',
      );
    }
    return array(vm['isolates'])
            .map(object)
            .firstWhere((value) => value['name'] == 'main')['id']
        as String;
  }
}

Map<String, (String, int)> parseAllocationCapture(String text) {
  final blocks = <String, (String, int)>{};
  final pattern = RegExp(r'^(0x[0-9a-f]+): (.+) \((\d+) bytes\)$');
  for (final line in const LineSplitter().convert(text)) {
    final match = pattern.firstMatch(line);
    if (match != null) blocks[match[1]!] = (match[2]!, int.parse(match[3]!));
  }
  return blocks;
}

List<Map<String, dynamic>> classGrowth(
  Map<String, (String, int)> before,
  Map<String, (String, int)> after,
) {
  Map<String, int> counts(Map<String, (String, int)> values) {
    final result = <String, int>{};
    for (final (kind, size) in values.values) {
      result[kind] = (result[kind] ?? 0) + size;
    }
    return result;
  }

  final a = counts(before), b = counts(after);
  return [
    for (final kind in {...a.keys, ...b.keys})
      {
        'allocator_class': kind,
        'bytes_before': a[kind] ?? 0,
        'bytes_after': b[kind] ?? 0,
        'bytes_delta': (b[kind] ?? 0) - (a[kind] ?? 0),
      },
  ]..sort(
    (a, b) => (b['bytes_delta'] as int).compareTo(a['bytes_delta'] as int),
  );
}

Future<void> verifyDiagnosticProcess(
  int pid, {
  bool stacks = false,
  bool executable = false,
}) async {
  final text =
      (await command(['/bin/ps', 'eww', '-p', '$pid', '-o', 'command='])).stdout
          as String;
  requireTool(
    text.contains('BLOAT_RETENTION_PROBE=1') &&
        (!stacks || text.contains('MallocStackLogging=1')) &&
        (!executable || text.contains('/Bloat.app/Contents/MacOS/Bloat')),
    'Refusing to inspect an unrelated process.',
  );
}
