import 'dart:io';

import 'package:bloat/dev/fixture_store.dart';
import 'package:bloat/dev/fixture_credentials.dart';
import 'package:bloat/platform/session_vault.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/services.dart';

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
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'macOS probes refuse the running product bundle before fixture setup',
    () async {
      const channel = MethodChannel('dev.slopbot.bloat/desktop');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      var id = 'dev.slopbot.bloat';
      messenger.setMockMethodCallHandler(channel, (call) async {
        expect(call.method, 'bundleIdentifier');
        return id;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      await expectLater(
        fixtureEnvironment(profileFixture: true),
        throwsStateError,
      );
      id = 'dev.slopbot.bloat.profile-fixture';
      await fixtureEnvironment(profileFixture: true);
    },
    skip: !Platform.isMacOS,
  );

  test(
    'browser fixture accepts an explicit local server and owns its store',
    () async {
      expect(validFixtureServer('http://127.0.0.1:8080'), isTrue);
      expect(validFixtureServer('http://127.0.0.1:8888/'), isTrue);
      for (final other in [
        'https://example.invalid:8080',
        'http://127.0.0.1',
        'http://127.0.0.1:8080/room',
      ]) {
        expect(validFixtureServer(other), isFalse);
      }
      final support = await Directory.systemTemp.createTemp(
        'bloat-browser-store-',
      );
      addTearDown(() => support.delete(recursive: true));
      final existing = await Directory(
        '${support.path}/${FixtureStore.browser.directory}/existing',
      ).create(recursive: true);
      final sentinel = await File('${existing.path}/keep')
          .writeAsString('existing data');
      await expectLater(
        FixtureStore.browser.prepare(support, 'existing'),
        throwsStateError,
      );
      expect(await sentinel.readAsString(), 'existing data');
      final owned = await FixtureStore.browser.prepare(support, 'example-run');
      expect(await FixtureStore.browser.prepare(support, 'example-run'), owned);
    },
  );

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
