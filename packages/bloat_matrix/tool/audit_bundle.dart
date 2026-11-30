import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'native_build.dart' show cachedSourceLibrary;

class NativeAuditFailure implements Exception {
  const NativeAuditFailure(this.message);
  final String message;
  @override
  String toString() => message;
}

Never _fail(String message) => throw NativeAuditFailure(message);
String digest(List<int> bytes) => sha256.convert(bytes).toString();
Object? _sorted(Object? value) => value is Map
    ? {
        for (final key in value.keys.cast<String>().toList()..sort())
          key: _sorted(value[key]),
      }
    : value is List
    ? value.map(_sorted).toList()
    : value;
String canonicalJson(Object? value) => jsonEncode(_sorted(value));
String _hex(List<int> bytes) =>
    bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

class _Image {
  _Image(this.bytes) : data = ByteData.sublistView(bytes);
  final Uint8List bytes;
  final ByteData data;
  void bounds(int offset, int length) {
    if (offset < 0 ||
        length < 0 ||
        offset > bytes.length ||
        length > bytes.length - offset) {
      _fail('Invalid native loader payload bounds.');
    }
  }

  int u32(int offset, [Endian order = Endian.little]) {
    bounds(offset, 4);
    return data.getUint32(offset, order);
  }

  int u64(int offset, [Endian order = Endian.little]) {
    bounds(offset, 8);
    return data.getUint64(offset, order);
  }

  Uint8List part(int offset, int length) {
    bounds(offset, length);
    return Uint8List.sublistView(bytes, offset, offset + length);
  }

  String fixed(int offset, int length) {
    final value = part(offset, length);
    var end = value.length;
    while (end > 0 && value[end - 1] == 0) {
      end--;
    }
    return ascii.decode(value.sublist(0, end));
  }
}

class NativeSlice {
  const NativeSlice(this.cpu, this.bytes);
  final int cpu;
  final Uint8List bytes;
}

List<NativeSlice> slices(Uint8List bytes) {
  final image = _Image(bytes);
  final magic = image.u32(0, Endian.big);
  if (magic != 0xcafebabe && magic != 0xcafebabf) {
    return [NativeSlice(image.u32(4), bytes)];
  }
  final count = image.u32(4, Endian.big);
  if (count < 1 || count > 16) {
    _fail('Invalid native universal architecture count.');
  }
  final stride = magic == 0xcafebabf ? 32 : 20;
  final tableEnd = 8 + count * stride;
  if (tableEnd > bytes.length) _fail('Truncated native architecture table.');
  final output = <NativeSlice>[], ranges = <(int, int)>[];
  final cpus = <int>{};
  for (var index = 0; index < count; index++) {
    final entry = 8 + index * stride;
    final cpu = image.u32(entry, Endian.big);
    final start = stride == 32
        ? image.u64(entry + 8, Endian.big)
        : image.u32(entry + 8, Endian.big);
    final length = stride == 32
        ? image.u64(entry + 16, Endian.big)
        : image.u32(entry + 12, Endian.big);
    if (start < 0 ||
        length <= 0 ||
        start > bytes.length ||
        length > bytes.length - start) {
      _fail('Invalid native universal architecture bounds.');
    }
    if (!cpus.add(cpu) ||
        start < tableEnd ||
        ranges.any((range) => start < range.$2 && range.$1 < start + length)) {
      _fail('Duplicate or overlapping native architecture.');
    }
    ranges.add((start, start + length));
    output.add(NativeSlice(cpu, image.part(start, length)));
  }
  return output;
}

Map<String, Map<String, Object?>> nativeSections(Uint8List bytes) {
  final image = _Image(bytes);
  if (bytes.length < 32 || image.u32(0) != 0xfeedfacf) {
    _fail('Native code audit requires a 64-bit Mach-O library.');
  }
  final count = image.u32(16);
  if (count > 4096) _fail('Invalid native Mach-O load command count.');
  var offset = 32;
  final result = <String, Map<String, Object?>>{};
  for (var i = 0; i < count; i++) {
    if (offset + 8 > bytes.length) {
      _fail('Truncated native Mach-O load command.');
    }
    final command = image.u32(offset), size = image.u32(offset + 4);
    if (size < 8 || size > bytes.length - offset) {
      _fail('Invalid native Mach-O load command.');
    }
    if (command == 0x19) {
      if (size < 72) _fail('Truncated native Mach-O segment.');
      final count = image.u32(offset + 64);
      if (72 + count * 80 > size) _fail('Invalid native Mach-O sections.');
      for (var index = 0; index < count; index++) {
        final section = offset + 72 + index * 80;
        final key =
            '${image.fixed(section + 16, 16)},${image.fixed(section, 16)}';
        final address = image.u64(section + 32),
            length = image.u64(section + 40);
        final start = image.u32(section + 48), flags = image.u32(section + 64);
        final zeroFill = {1, 0xc, 0x12}.contains(flags & 0xff);
        if (result.containsKey(key) ||
            length < 0 ||
            !zeroFill &&
                (start > bytes.length || length > bytes.length - start)) {
          _fail('Invalid native Mach-O section bounds or duplicate section.');
        }
        result[key] = {
          'address': address,
          'bytes': length,
          'flags': flags,
          'sha256': zeroFill ? null : digest(image.part(start, length)),
        };
      }
    }
    offset += size;
  }
  if ((result['__TEXT,__text']?['bytes'] as int? ?? 0) == 0) {
    _fail('The native executable section is absent.');
  }
  return result;
}

class LoadCommand {
  const LoadCommand(this.command, this.bytes);
  final int command;
  final Uint8List bytes;
}

List<LoadCommand> loadCommands(Uint8List bytes) {
  final image = _Image(bytes);
  if (bytes.length < 32 || image.u32(0) != 0xfeedfacf) {
    _fail('Native loader audit requires a 64-bit Mach-O library.');
  }
  final count = image.u32(16), total = image.u32(20);
  if (count > 4096 || total > bytes.length - 32) {
    _fail('Invalid native load command bounds.');
  }
  var offset = 32;
  final result = <LoadCommand>[];
  for (var i = 0; i < count; i++) {
    if (offset + 8 > 32 + total) _fail('Truncated native load command.');
    final command = image.u32(offset), size = image.u32(offset + 4);
    if (size < 8 || size % 4 != 0 || size > 32 + total - offset) {
      _fail('Invalid native load command size.');
    }
    result.add(LoadCommand(command, image.part(offset, size)));
    offset += size;
  }
  if (offset != 32 + total) _fail('Unaccounted native load command bytes.');
  return result;
}

List<Object> loaderIdentity(Uint8List bytes) {
  final commands = loadCommands(bytes), image = _Image(bytes);
  final symbols = <List<Object>>[], names = <List<Object>>[];
  final tables = commands.where((c) => c.command == 2).toList();
  if (tables.length > 1) _fail('Duplicate native symbol table.');
  if (tables.isNotEmpty) {
    final table = _Image(tables.single.bytes);
    if (table.bytes.length != 24) _fail('Invalid native symbol table command.');
    final symoff = table.u32(8),
        count = table.u32(12),
        stroff = table.u32(16),
        size = table.u32(20);
    final strings = image.part(stroff, size),
        entries = _Image(image.part(symoff, count * 16));
    for (var offset = 0; offset < entries.bytes.length; offset += 16) {
      final index = entries.u32(offset),
          kind = entries.bytes[offset + 4],
          section = entries.bytes[offset + 5];
      final desc = entries.data.getUint16(offset + 6, Endian.little),
          value = entries.u64(offset + 8);
      if (index >= strings.length) _fail('Invalid native symbol string index.');
      var end = index;
      while (end < strings.length && strings[end] != 0) {
        end++;
      }
      if (end == strings.length) _fail('Unterminated native symbol name.');
      final item = <Object>[
        _hex(strings.sublist(index, end)),
        kind,
        section,
        desc,
        value,
      ];
      names.add(item);
      if (kind & 1 != 0 && kind & 0xe0 == 0) symbols.add(item);
    }
  }
  final normalized = <Object>[];
  for (final item in commands) {
    final command = item.command, raw = item.bytes, entry = _Image(item.bytes);
    if (command == 2 || command == 0x1d) continue;
    if (command == 0x19) {
      if (raw.length < 72) _fail('Truncated native segment.');
      normalized.add(
        entry.fixed(8, 16) == '__LINKEDIT'
            ? [
                command,
                _hex(entry.part(8, 24)),
                _hex(entry.part(40, 8)),
                _hex(entry.part(56, raw.length - 56)),
              ]
            : [command, _hex(raw)],
      );
    } else if (command == 0xd) {
      if (raw.length < 24) _fail('Invalid native install-name command.');
      final index = entry.u32(8);
      if (index < 24 || index >= raw.length) {
        _fail('Invalid native install-name command.');
      }
      final name = ascii.decode(
        raw.sublist(index).takeWhile((b) => b != 0).toList(),
      );
      if (!{
        '@rpath/libbloat_core.dylib',
        '@rpath/bloat_core.framework/bloat_core',
      }.contains(name)) {
        _fail('Unexpected native install name.');
      }
      normalized.add([command, _hex(entry.part(12, 12))]);
    } else if (command == 0x22 || command == 0x80000022) {
      if (raw.length != 48) _fail('Invalid native dyld-info command.');
      normalized.add([
        command,
        [
          for (var i = 0; i < 10; i += 2)
            digest(image.part(entry.u32(8 + i * 4), entry.u32(12 + i * 4))),
        ],
      ]);
    } else if ({
      0x80000033,
      0x80000034,
      0x26,
      0x29,
      0x1e,
      0x2e,
    }.contains(command)) {
      if (raw.length != 16) _fail('Invalid native linkedit command.');
      final start = entry.u32(8), size = entry.u32(12);
      normalized.add([command, size, digest(image.part(start, size))]);
    } else if (command == 0xb) {
      if (raw.length != 80) _fail('Invalid native dynamic-symbol command.');
      final fields = [for (var i = 0; i < 18; i++) entry.u32(8 + i * 4)];
      if ([7, 9, 11, 15, 17].any((i) => fields[i] != 0)) {
        _fail('Unsupported native dynamic relocation tables.');
      }
      final indirect = _Image(image.part(fields[12], fields[13] * 4)),
          targets = <Object>[];
      for (var offset = 0; offset < indirect.bytes.length; offset += 4) {
        final index = indirect.u32(offset);
        if (index & 0xc0000000 != 0) {
          targets.add(index);
        } else if (index < names.length) {
          targets.add(names[index]);
        } else {
          _fail('Invalid native indirect-symbol index.');
        }
      }
      normalized.add([command, targets]);
    } else {
      normalized.add([command, _hex(raw)]);
    }
  }
  symbols.sort((a, b) {
    for (var i = 0; i < a.length; i++) {
      final order = i == 0
          ? (a[i] as String).compareTo(b[i] as String)
          : (a[i] as int).compareTo(b[i] as int);
      if (order != 0) return order;
    }
    return 0;
  });
  return [
    [for (var i = 0; i < 4; i++) image.u32(i * 4)],
    [image.u32(24), image.u32(28)],
    normalized,
    symbols,
  ];
}

void compareLoaders(Uint8List actual, Uint8List source) {
  if (canonicalJson(loaderIdentity(actual)) !=
      canonicalJson(loaderIdentity(source))) {
    _fail(
      'Packaged native loader metadata differs from the locked source build.',
    );
  }
}

(String, String) compareSections(Uint8List actual, Uint8List source) {
  final sections = nativeSections(actual);
  if (canonicalJson(sections) != canonicalJson(nativeSections(source))) {
    _fail('Packaged native sections differ from the locked source build.');
  }
  compareLoaders(actual, source);
  return (
    sections['__TEXT,__text']!['sha256']! as String,
    digest(utf8.encode(canonicalJson(sections))),
  );
}

Future<void> _checked(List<String> command) async {
  final result = await Process.run(command.first, command.skip(1).toList());
  if (result.exitCode != 0) {
    _fail('${command.first} failed (${result.exitCode}). ${result.stderr}');
  }
}

Future<String> _capture(List<String> command) async {
  final result = await Process.run(command.first, command.skip(1).toList());
  if (result.exitCode != 0) {
    _fail('${command.first} failed (${result.exitCode}). ${result.stderr}');
  }
  return result.stdout as String;
}

int loadNativeAbi(String binary) => DynamicLibrary.open(binary)
    .lookupFunction<Uint32 Function(), int Function()>('bloat_abi_version')();

Directory _defaultPackage() {
  for (final start in [
    Directory.fromUri(Platform.script.resolve('.')),
    Directory.current,
  ]) {
    var directory = start.absolute;
    while (true) {
      final package = Directory('${directory.path}/packages/bloat_matrix');
      if (File('${directory.path}/AGENTS.md').existsSync() &&
          File('${package.path}/rust/include/bloat_matrix.h').existsSync()) {
        return package;
      }
      if (directory.parent.path == directory.path) break;
      directory = directory.parent;
    }
  }
  _fail(
    'Run the native audit from the Bloat checkout or supply its package directory.',
  );
}

Future<Map<String, Object>> auditBundle(
  Directory bundle, {
  Directory? package,
  Future<String> Function(List<String>) captureCommand = _capture,
  Future<void> Function(List<String>) verifyCommand = _checked,
  int Function(String) loadAbi = loadNativeAbi,
}) async {
  package ??= _defaultPackage();
  final binary = File(
    '${bundle.absolute.path}/Contents/Frameworks/bloat_core.framework/Versions/A/bloat_core',
  );
  final header = await File('${package.path}/rust/include/bloat_matrix.h')
      .readAsString();
  final expected = int.parse(
    RegExp(r'Desktop ABI v(\d+)').firstMatch(header)!.group(1)!,
  );
  final bytes = await binary.readAsBytes();
  final lock =
      jsonDecode(await File('${package.path}/dnix.lock').readAsString()) as Map;
  final files = lock['files'] as Map;
  final code = <String, String>{}, sections = <String, String>{};
  for (final slice in slices(bytes)) {
    final target = {
      0x100000c: 'aarch64-apple-darwin',
      0x1000007: 'x86_64-apple-darwin',
    }[slice.cpu];
    if (target == null || !files.containsKey('$target/libbloat_core.dylib')) {
      _fail(
        'The native framework contains an architecture without a verified source lock.',
      );
    }
    final sourceRoot = Directory(
      '${package.path}/.dart_tool/dnix-source/$target',
    );
    Uint8List? source;
    if (await sourceRoot.exists()) {
      final candidates =
          await sourceRoot
                .list(followLinks: false)
                .where((e) => e is Directory)
                .toList()
            ..sort((a, b) => a.path.compareTo(b.path));
      for (final directory in candidates) {
        final candidate = cachedSourceLibrary(directory as Directory, target);
        if (!await candidate.exists()) continue;
        final value = await candidate.readAsBytes();
        if (digest(value) == files['$target/libbloat_core.dylib']) {
          source = slices(value)
              .where((s) => s.cpu == slice.cpu)
              .firstOrNull
              ?.bytes;
          if (source != null) break;
        }
      }
    }
    if (source == null) {
      _fail(
        'No local source build matches dnix.lock; rebuild through the mandatory hook.',
      );
    }
    final comparison = compareSections(slice.bytes, source);
    code[target] = comparison.$1;
    sections[target] = comparison.$2;
  }
  final links = await captureCommand(['/usr/bin/otool', '-L', binary.path]);
  for (final line
      in const LineSplitter()
          .convert(links)
          .where((line) => line.isNotEmpty && RegExp(r'^\s').hasMatch(line))) {
    final dependency = line.trim().split(' (compatibility version').first;
    if (![
      '@rpath/',
      '@loader_path/',
      '/System/Library/',
      '/usr/lib/',
    ].any(dependency.startsWith)) {
      _fail('The packaged native framework refers to an external build path.');
    }
  }
  await verifyCommand([
    '/usr/bin/codesign',
    '--verify',
    '--deep',
    '--strict',
    bundle.absolute.path,
  ]);
  if (digest(await binary.readAsBytes()) != digest(bytes)) {
    _fail('The native framework changed during its audit.');
  }
  final actual = loadAbi(binary.path);
  if (actual != expected) {
    _fail('The packaged native ABI does not match the package schema.');
  }
  return {
    'abi': actual,
    'external_build_paths_absent': true,
    'native_loader_matches_locked_source': true,
    'native_code_matches_locked_source': true,
    'native_code_sha256': code,
    'native_sections_match_locked_source': true,
    'native_sections_sha256': sections,
  };
}

Future<void> main(List<String> arguments) async {
  if (arguments.length == 1 && {'--help', '-h'}.contains(arguments.single)) {
    stdout.writeln('Usage: dart audit_bundle.dart APP');
    return;
  }
  if (arguments.length != 1) {
    stderr.writeln('Usage: dart audit_bundle.dart APP');
    exitCode = 2;
    return;
  }
  try {
    stdout.writeln(
      jsonEncode(
        await auditBundle(
          Directory(arguments.single),
          package: Directory.fromUri(Platform.script.resolve('../')),
        ),
      ),
    );
  } catch (error) {
    stderr.writeln(error);
    exitCode = 1;
  }
}
