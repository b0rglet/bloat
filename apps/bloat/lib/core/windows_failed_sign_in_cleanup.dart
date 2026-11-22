import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/services.dart';

const _intent = '.bloat-discard-failed-sign-in';
const _retiredSuffix = '.discard-failed-sign-in';
final _storeId = RegExp(r'^[a-f0-9]{32}$');
final _active = <String>{};

Future<bool> _isDirectory(Directory dir) async =>
    await FileSystemEntity.type(dir.path, followLinks: false) ==
    FileSystemEntityType.directory;

Future<bool> _hasIntent(Directory dir) async =>
    await FileSystemEntity.type('${dir.path}/$_intent', followLinks: false) ==
    FileSystemEntityType.file;

// Return after the first attempt so a sharing violation cannot replace or stall
// the sign-in error. Keep one retry per path while Windows holds a handle.
Future<void> _retry(Directory dir, Future<void> Function() action) async {
  final key = dir.absolute.uri.normalizePath().toFilePath().toLowerCase();
  if (!_active.add(key)) return;
  Future<void> attempt(int seconds) async {
    try {
      await action();
      _active.remove(key);
    } on FileSystemException {
      Timer(
        Duration(seconds: seconds),
        () => attempt(math.min(seconds * 2, 30)),
      );
    }
  }

  await attempt(1);
}

Future<void> _removeRetired(Directory dir) => _retry(dir, () async {
  if (await _isDirectory(dir)) await dir.delete(recursive: true);
});

Future<void> _retire(Directory dir, {required bool newlyFailed}) =>
    _retry(dir, () async {
      if (!await _isDirectory(dir)) return;
      if (newlyFailed) await File('${dir.path}/$_intent').create();
      if (!await _hasIntent(dir)) return;
      // Rename before recursive deletion. A crash or partial delete can
      // then erase the marker without losing ownership of the directory.
      final retired = await dir.rename('${dir.path}$_retiredSuffix');
      await _removeRetired(retired);
    });

/// Called only for a fresh failed attempt, before any credential write began.
Future<void> discardWindowsSignInStore(Directory dir) =>
    _retire(dir, newlyFailed: true);

/// Resume only explicit deletion intents and already-retired directories.
Future<void> _resume(Directory accounts) => _retry(accounts, () async {
  if (!await _isDirectory(accounts)) return;
  final entries = await accounts.list(followLinks: false).toList();
  for (final dir in entries) {
    if (dir is! Directory) continue;
    final name = dir.uri.pathSegments.lastWhere((part) => part.isNotEmpty);
    if (name.endsWith(_retiredSuffix) &&
        _storeId.hasMatch(
          name.substring(0, name.length - _retiredSuffix.length),
        )) {
      await _removeRetired(dir);
    } else if (_storeId.hasMatch(name) && await _hasIntent(dir)) {
      await _retire(dir, newlyFailed: false);
    }
  }
});

Future<void> resumeWindowsSignInCleanupAtStartup() async {
  try {
    final roots = await const MethodChannel('dev.slopbot.bloat/desktop')
        .invokeListMethod<String>('accountDirectories');
    for (final root in roots ?? const <String>[]) {
      await _resume(Directory(root));
    }
  } on PlatformException {
    // Startup can proceed. The durable intents will be retried on next launch.
  }
}
