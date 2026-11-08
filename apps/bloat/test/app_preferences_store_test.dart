import 'package:bloat/core/appearance.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/workspace.dart';
import 'package:bloat/platform/app_preferences.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const store = AppPreferencesStore(namespace: 'preferences-test');
  String? saved;
  var fail = false;
  setUp(() {
    saved = null;
    fail = false;
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (fail) throw PlatformException(code: 'fixture');
      if (call.method == 'read') return saved;
      saved = (call.arguments as Map)['value'] as String;
      return null;
    });
  });
  tearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
    debugDefaultTargetPlatformOverride = null;
  });

  test(
    'missing preferences allow one workspace migration without account data',
    () async {
      expect(await store.read(), isNull);
      final migrated = AppPreferences.fromWorkspace(
        const WorkspaceSnapshot(
          appearance: AppearancePreferences(
            palette: BloatPalette.orange,
            clockFormat: ClockFormat.twelveHour,
          ),
          usernameWidth: 180,
          sidebarWidth: 310,
          drafts: {'private-room': 'private-draft'},
        ),
      );
      await store.write(migrated);
      final restored = (await store.read())!;
      expect(restored.appearance.palette, BloatPalette.orange);
      expect(restored.appearance.clockFormat, ClockFormat.twelveHour);
      expect(restored.usernameWidth, 180);
      expect(restored.sidebarWidth, 310);
      expect(saved, isNot(contains('private-draft')));
    },
  );

  test(
    'global navigation persists account-qualified Space and clears explicitly',
    () async {
      final prefs = AppPreferences(
        grouped: false,
        selectedAccountId: 'a' * 32,
        selectedSpaceAccountId: 'b' * 32,
        selectedSpaceId: '!space:matrix.invalid',
      );
      await store.write(prefs);
      expect((await store.read())!.toJson(), prefs.toJson());
      await store.write(
        prefs.copyWith(
          selectedAccountId: null,
          selectedSpaceAccountId: null,
          selectedSpaceId: null,
        ),
      );
      final cleared = (await store.read())!;
      expect(cleared.selectedAccountId, isNull);
      expect(cleared.selectedSpaceId, isNull);
      expect(cleared.grouped, isFalse);
    },
  );

  test('malformed data and storage failures cannot replace preferences with defaults', () async {
    saved = 'invalid';
    await expectLater(store.read(), throwsA(isA<ChatFailure>()));
    expect(saved, 'invalid');
    await expectLater(
      store.write(const AppPreferences(sidebarWidth: 1)),
      throwsA(isA<ChatFailure>()),
    );
    expect(saved, 'invalid');
    fail = true;
    await expectLater(store.read(), throwsA(isA<ChatFailure>()));
    await expectLater(
      store.write(const AppPreferences()),
      throwsA(isA<ChatFailure>()),
    );
    expect(saved, 'invalid');
  });
}
