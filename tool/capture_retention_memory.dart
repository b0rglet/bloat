import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';

import 'lib/desktop_acceptance.dart';
import 'lib/retention_diagnostics.dart';

Future<void> main(List<String> arguments) => cli(() async {
  final args =
      (ArgParser()
            ..addOption('interval', defaultsTo: '120')
            ..addOption('captures', defaultsTo: '4'))
          .parse(arguments);
  requireTool(
    args.rest.length == 2,
    'Usage: dart tool/capture_retention_memory.dart LOG OUTPUT [--interval N] [--captures N]',
  );
  final interval = int.parse(args['interval'] as String),
      captures = int.parse(args['captures'] as String),
      output = args.rest[1];
  requireTool(
    interval >= 0 && captures > 0,
    'Invalid diagnostic interval or count.',
  );
  Directory(output).createSync(recursive: true);
  final vm = await VmDiagnostic.wait(args.rest[0]);
  final isolate = await vm.mainIsolate();
  final metadata = <String, dynamic>{
    'diagnostic_only': true,
    'forced_gc': true,
    'native_no_content': true,
    'interval_seconds': interval,
    'requested_captures': captures,
    'pid': vm.start['pid'],
    'captures': <Object>[],
  };
  final watch = Stopwatch()..start();
  for (var index = 0; index < captures; index++) {
    final delay = Duration(seconds: index * interval) - watch.elapsed;
    if (delay > Duration.zero) await Future<void>.delayed(delay);
    final before = await vm.rpc('getMemoryUsage', {'isolateId': isolate});
    final profile = await vm.rpc('getAllocationProfile', {
      'isolateId': isolate,
      'gc': 'true',
    });
    await Future<void>.delayed(const Duration(milliseconds: 250));
    final after = await vm.rpc('getMemoryUsage', {'isolateId': isolate});
    final classes = [
      for (final raw in array(profile['members']))
        (() {
          final row = object(raw);
          return {
            for (final key in [
              'instancesCurrent',
              'bytesCurrent',
              'accumulatedSize',
              'instancesAccumulated',
            ])
              if (row.containsKey(key)) key: row[key],
            'class': object(row['class'])['name'],
          };
        })(),
    ];
    writeJson('$output/dart-$index.json', {
      'before_gc': before,
      'after_gc': after,
      'classes': classes,
    });
    await diagnosticCommand([
      'heap',
      '-s',
      '--noContent',
      '-q',
      '${vm.start['pid']}',
    ], '$output/heap-$index.txt');
    await diagnosticCommand([
      'vmmap',
      '-summary',
      '${vm.start['pid']}',
    ], '$output/vmmap-$index.txt');
    final entry = {
      'index': index,
      'elapsed_seconds': watch.elapsedMicroseconds / 1e6,
      'before_gc': before,
      'after_gc': after,
    };
    (metadata['captures'] as List).add(entry);
    writeJson('$output/interventions.json', metadata);
    stdout.writeln(jsonEncode(entry));
  }
});
