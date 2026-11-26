import 'dart:io';

import 'package:bloat/dev/fixture_store.dart';
import 'package:bloat/platform/session_vault.dart';
import 'package:flutter_test/flutter_test.dart';

class _Vault extends SessionVault {
  _Vault(this.calls, String scope) : super(namespace: scope);
  final List<String> calls;
  @override
  Future<void> delete() async => calls.add(namespace);
  @override
  Future<void> deleteArchivedStoreKey(String id) async =>
      calls.add('$namespace/$id');
}

void main() {
  test(
    'the next fixture run retires abandoned owned keys and stores only',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'bloat-fixture-sweep-',
      );
      addTearDown(() => root.delete(recursive: true));
      final calls = <String>[];
      SessionVault vault(String namespace) => _Vault(calls, namespace);
      final owned = await FixtureStore.idle.prepare(
        root,
        'old',
        launchScope: 'a' * 64,
        openVault: vault,
      );
      final id = 'a' * 32;
      await Directory('$owned/accounts/$id').create(recursive: true);
      final other = await Directory('${Directory(owned).parent.path}/preserve')
          .create();
      final anotherCheckout = await FixtureStore.idle.prepare(
        root,
        'elsewhere',
        launchScope: 'b' * 64,
        openVault: vault,
      );
      final unscoped = await FixtureStore.idle.prepare(
        root,
        'manual',
        openVault: vault,
      );
      final next = await FixtureStore.idle.prepare(
        root,
        'current',
        launchScope: 'a' * 64,
        openVault: vault,
      );
      expect(calls, ['bloat.idle.old/$id', 'bloat.idle.old']);
      expect(await Directory(owned).exists(), isFalse);
      expect(await Directory(next).exists(), isTrue);
      expect(await other.exists(), isTrue);
      expect(await Directory(anotherCheckout).exists(), isTrue);
      expect(await Directory(unscoped).exists(), isTrue);
      await expectLater(
        FixtureStore.idle.prepare(root, '../escape', openVault: vault),
        throwsStateError,
      );
    },
  );
}
