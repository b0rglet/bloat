import 'dart:convert';
import 'dart:io';

import 'lib/tool_runtime.dart';

Future<Map<String, dynamic>> owned(String slot) async {
  if (await FileSystemEntity.type(slot, followLinks: false) !=
      FileSystemEntityType.directory) {
    throw ToolFailure('The alpha slot must be an owned directory.');
  }
  Map<String, dynamic> receipt;
  try {
    receipt = Map<String, dynamic>.from(
      jsonDecode(await File('$slot/manifest.json').readAsString()) as Map,
    );
  } on Object {
    throw ToolFailure('Refusing to replace an alpha slot without its receipt.');
  }
  if (receipt['installer'] != 'bloat-private-alpha-v1' ||
      await FileSystemEntity.type('$slot/Bloat.app', followLinks: false) !=
          FileSystemEntityType.directory) {
    throw ToolFailure('Refusing to replace an unrecognized alpha slot.');
  }
  return receipt;
}

Future<void> recover(String root) async {
  final current = '$root/current', previous = '$root/previous';
  if (await FileSystemEntity.isLink(current) ||
      await FileSystemEntity.isLink(previous)) {
    throw ToolFailure('Alpha installation slots cannot be symbolic links.');
  }
  if (!await Directory(current).exists() &&
      await Directory(previous).exists()) {
    await owned(previous);
    await Directory(previous).rename(current);
  }
}

typedef SlotRename = Future<void> Function(String source, String destination);
Future<void> _rename(String source, String destination) async {
  await Directory(source).rename(destination);
}

/// Atomically swap complete app/receipt slots and roll back ordinary failures.
/// A process crash between renames leaves a complete recoverable previous slot.
Future<String> promote(
  String root,
  String staged, {
  SlotRename rename = _rename,
}) async {
  await recover(root);
  await owned(staged);
  final current = '$root/current', previous = '$root/previous';
  final retired = '$root/.retired-${secureHex(16)}';
  var movedCurrent = false, movedPrevious = false;
  try {
    if (await Directory(previous).exists()) {
      await owned(previous);
      await rename(previous, retired);
      movedPrevious = true;
    }
    if (await Directory(current).exists()) {
      await owned(current);
      await rename(current, previous);
      movedCurrent = true;
    }
    await rename(staged, current);
  } catch (_) {
    if (movedCurrent && !await Directory(current).exists()) {
      await rename(previous, current);
    }
    if (movedPrevious && !await Directory(previous).exists()) {
      await rename(retired, previous);
    }
    rethrow;
  }
  if (movedPrevious) await Directory(retired).delete(recursive: true);
  return '$current/Bloat.app';
}
