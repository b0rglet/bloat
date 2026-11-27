import 'dart:async';
import 'dart:io';

import 'package:bloat_matrix/bloat_matrix.dart' as matrix;
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import '../platform/account_registry.dart';
import 'maintenance_backend.dart';
import 'models.dart';
import 'native_model_adapters.dart';

typedef HistoryArchiveOpener =
    Future<matrix.HistoryArchive> Function({
      required String dataPath,
      required String storeSecret,
      required String userId,
      required String deviceId,
    });

Future<ArchiveCatalog<ArchivedHistoryBackend>> loadHistoryArchives({
  AccountRegistry registry = const AccountRegistry(),
  String? storageRoot,
  @visibleForTesting HistoryArchiveOpener open = matrix.HistoryArchive.open,
}) async {
  final roots = storageRoot == null && Platform.isWindows
      ? (await const MethodChannel('dev.slopbot.bloat/desktop')
            .invokeListMethod<String>('accountDirectories'))!
      : ['${storageRoot ?? (await getApplicationSupportDirectory()).path}/accounts'];
  final localIds = <String>{};
  for (final root in roots.toSet()) {
    final directory = Directory(root);
    if (!await directory.exists()) continue;
    await for (final entry in directory.list(followLinks: false)) {
      if (entry is! Directory) continue;
      final id = entry.uri.pathSegments.where((s) => s.isNotEmpty).last;
      if (RegExp(r'^[a-f0-9]{32}$').hasMatch(id)) {
        localIds.add(id);
      }
    }
  }
  final catalog = await registry.listArchives(localIds);
  return (
    unreadable: catalog.unreadable,
    damaged: catalog.damaged,
    entries: [
      for (final info in catalog.entries)
        NativeHistoryArchive(info, () async {
          final locations = <String>[];
          for (final root in roots.toSet()) {
            // The Windows runner returns extended-length (\\?\) roots, under
            // which '/' is an ordinary character for the native store.
            final path = '$root${Platform.pathSeparator}${info.storeId}';
            if (await FileSystemEntity.type(path, followLinks: false) ==
                FileSystemEntityType.directory) {
              locations.add(path);
            }
          }
          if (locations.length != 1) {
            throw const ChatFailure(
              'The local files for this archive are missing or ambiguous.',
            );
          }
          final record = await registry
              .vaultForAccount(info.storeId)
              .readArchivedKey(info.storeId);
          if (record == null || record.info != info) {
            throw const ChatFailure(
              'The secure key for this archived account is unavailable.',
            );
          }
          return coreCall(
            () => open(
              dataPath: locations.single,
              storeSecret: record.secret,
              userId: info.userId,
              deviceId: info.deviceId,
            ),
          );
        }),
    ],
  );
}

class NativeHistoryArchive implements ArchivedHistoryBackend {
  NativeHistoryArchive(this._info, this._open);
  final ArchivedAccountInfo _info;
  final Future<matrix.HistoryArchive> Function() _open;
  Future<matrix.HistoryArchive>? _opening;
  bool _disposed = false;
  int _users = 0;
  Timer? _idle;

  Future<matrix.HistoryArchive> _acquire() {
    _idle?.cancel();
    _users++;
    return _reader();
  }

  void _release() {
    if (--_users != 0 || _disposed || _opening == null) return;
    _idle = Timer(const Duration(seconds: 30), () async {
      final pending = _opening;
      if (pending == null) return;
      try {
        final reader = await pending;
        if (_users == 0 && !_disposed && identical(_opening, pending)) {
          _opening = null;
          reader.dispose();
        }
      } on ChatFailure {
        // An unsuccessful open already cleared the cached reader.
      }
    });
  }

  @override
  String get storeId => _info.storeId;
  @override
  String get userId => _info.userId;
  @override
  String get deviceId => _info.deviceId;

  Future<matrix.HistoryArchive> _reader() {
    if (_disposed) throw const ChatFailure('This archive is closed.');
    return _opening ??= _open().then(
      (reader) {
        if (_disposed) {
          reader.dispose();
          throw const ChatFailure('This archive is closed.');
        }
        return reader;
      },
      onError: (Object error, StackTrace stack) {
        _opening = null;
        Error.throwWithStackTrace(
          error is ChatFailure
              ? error
              : const ChatFailure(
                  'Could not unlock this archived account. Check secure storage and retry.',
                ),
          stack,
        );
      },
    );
  }

  @override
  Stream<CachedSearchSnapshot> searchCachedMessages(
    String query, {
    String? roomId,
    bool oldestFirst = false,
  }) {
    late StreamController<CachedSearchSnapshot> output;
    StreamSubscription<CachedSearchSnapshot>? active;
    var cancelled = false;
    output = StreamController(
      onListen: () async {
        try {
          final reader = await _acquire();
          if (cancelled) return;
          active = mapCachedSearchSnapshots(
            reader.search(query, roomId: roomId, oldestFirst: oldestFirst),
          ).listen(output.add, onError: output.addError, onDone: output.close);
          if (output.isPaused) active!.pause();
        } catch (error, stack) {
          if (!cancelled) {
            output.addError(error, stack);
            await output.close();
          }
        }
      },
      onPause: () => active?.pause(),
      onResume: () => active?.resume(),
      onCancel: () async {
        cancelled = true;
        try {
          await active?.cancel();
        } finally {
          _release();
        }
      },
    );
    return output.stream;
  }

  @override
  Future<void> nextCachedSearchPage(int searchId) async {
    final reader = await _reader();
    await coreCall(() => reader.nextPage(searchId));
  }

  @override
  Future<List<CachedMessageMatch>> contextFor(CachedMessageMatch match) async {
    try {
      final reader = await _acquire();
      final rows = await coreCall(
        () => reader.context(
          match.roomId,
          match.eventId,
          threadRoot: match.threadRoot,
        ),
      );
      return rows.map(toCachedMessageMatch).toList(growable: false);
    } finally {
      _release();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _idle?.cancel();
    unawaited(
      _opening?.then<void>(
        (reader) => reader.dispose(),
        onError: (Object _) {},
      ),
    );
  }
}
