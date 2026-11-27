import 'dart:io';

import '../platform/session_vault.dart';
import 'fixture_credentials.dart';

enum FixtureStore {
  browser('browser-integration', 'bloat.oauth.integration'),
  idle('idle-probe', 'bloat.idle'),
  retention('retention-probe', 'bloat.retention'),
  sleep('sleep-probe', 'bloat.sleep'),
  notifications('notification-acceptance', 'bloat.notifications');

  const FixtureStore(this.directory, this.namespace);
  final String directory, namespace;

  /// Desktop acceptance launchers hold the build lock for their entire run.
  /// Reclaim only directories marked by a launcher sharing that checkout lock.
  Future<String> prepare(
    Directory support,
    String run, {
    String? launchScope,
    SessionVault Function(String namespace)? openVault,
  }) async {
    if (!validFixtureRun(run)) {
      throw StateError('Invalid fixture run identifier.');
    }
    if (launchScope != null &&
        !RegExp(r'^[a-f0-9]{64}$').hasMatch(launchScope)) {
      throw StateError('Invalid fixture launcher identifier.');
    }
    String owner(String id) => '$namespace/${launchScope ?? 'unscoped'}/$id';
    final parentName = launchScope == null
        ? directory
        : '$directory.$launchScope';
    final parent = Directory('${support.path}/$parentName');
    final parentType = await FileSystemEntity.type(
      parent.path,
      followLinks: false,
    );
    if (parentType == FileSystemEntityType.notFound) {
      await parent.create(recursive: true);
    } else if (parentType != FileSystemEntityType.directory) {
      throw StateError('Fixture storage is not a local directory.');
    }
    final current = Directory('${parent.path}/$run');
    final type = await FileSystemEntity.type(current.path, followLinks: false);
    final marker = File('${current.path}/.bloat-owned-fixture');
    if (type == FileSystemEntityType.notFound) {
      await current.create();
      await marker.writeAsString(owner(run), flush: true);
    } else if (type != FileSystemEntityType.directory ||
        await FileSystemEntity.type(marker.path, followLinks: false) !=
            FileSystemEntityType.file ||
        await marker.readAsString() != owner(run)) {
      throw StateError(
        'The requested fixture directory already exists and is not owned by this run.',
      );
    }
    if (launchScope == null) return current.path;
    await for (final entry in parent.list(followLinks: false)) {
      if (entry is! Directory) continue;
      final old = entry.uri.pathSegments.lastWhere((s) => s.isNotEmpty);
      if (old == run || !validFixtureRun(old)) continue;
      final marker = File('${entry.path}/.bloat-owned-fixture');
      if (await FileSystemEntity.type(marker.path, followLinks: false) !=
              FileSystemEntityType.file ||
          await marker.readAsString() != owner(old)) {
        continue;
      }
      final vault =
          openVault?.call('$namespace.$old') ??
          SessionVault(namespace: '$namespace.$old');
      final accounts = Directory('${entry.path}/accounts');
      if (await FileSystemEntity.type(accounts.path, followLinks: false) ==
          FileSystemEntityType.directory) {
        await for (final account in accounts.list(followLinks: false)) {
          if (account is! Directory) continue;
          final id = account.uri.pathSegments.lastWhere((s) => s.isNotEmpty);
          if (RegExp(r'^[a-f0-9]{32}$').hasMatch(id)) {
            await vault.deleteArchivedStoreKey(id);
          }
        }
      }
      await vault.delete();
      await entry.delete(recursive: true);
    }
    return current.path;
  }
}
