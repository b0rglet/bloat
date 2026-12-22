import 'package:bloat/core/appearance.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/workspace.dart';
import 'package:bloat/platform/app_preferences.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/secure_storage.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  String? saved;
  var fail = false;
  final store = AppPreferencesStore(
    namespace: 'preferences-test',
    storage: CallbackSecureAppStorage((method, key, value) async {
      if (fail) throw PlatformException(code: 'fixture');
      if (method == 'read') return saved;
      saved = value;
      return null;
    }),
  );
  setUp(() {
    saved = null;
    fail = false;
  });

  test(
    'missing preferences allow one workspace migration without account data',
    () async {
      expect(await store.read(), isNull);
      final migrated = AppPreferences.fromWorkspace(
        const WorkspaceSnapshot(
          appearance: AppearancePreferences(
            showInlineImages: false,
            showJoinsAndLeaves: true,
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
      expect(AppearancePreferences.fromJson({}).showInlineImages, isTrue);
      expect(restored.appearance.showInlineImages, isFalse);
      expect(AppearancePreferences.fromJson({}).showJoinsAndLeaves, isFalse);
      expect(restored.appearance.showJoinsAndLeaves, isTrue);
      expect(restored.appearance.palette, BloatPalette.orange);
      expect(restored.appearance.clockFormat, ClockFormat.twelveHour);
      expect(restored.usernameWidth, 180);
      expect(restored.sidebarWidth, 310);
      expect(saved, isNot(contains('private-draft')));
    },
  );

  test(
    'hover actions persist in button order and ignore names this build lacks',
    () async {
      await store.write(
        const AppPreferences(
          appearance: AppearancePreferences(
            hoverActions: {MessageHoverAction.copy, MessageHoverAction.reply},
          ),
        ),
      );
      expect((await store.read())!.appearance.hoverActions, {
        MessageHoverAction.reply,
        MessageHoverAction.copy,
      });
      expect(
        const AppearancePreferences(
          hoverActions: {MessageHoverAction.copy, MessageHoverAction.reply},
        ).toJson()['hoverActions'],
        ['reply', 'copy'],
      );
      expect(const AppearancePreferences().toJson()['hoverActions'], isEmpty);
      expect(AppearancePreferences.fromJson({}).hoverActions, isEmpty);
      expect(
        AppearancePreferences.fromJson({
          'hoverActions': ['copy', 'a-later-action', 7],
        }).hoverActions,
        {MessageHoverAction.copy},
      );
      expect(
        AppearancePreferences.fromJson({'hoverActions': 'reply'}).hoverActions,
        isEmpty,
      );
    },
  );

  test(
    'global navigation persists account-qualified Space and clears explicitly',
    () async {
      final prefs = AppPreferences(
        grouped: false,
        recentRoomsFirst: true,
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
      expect(cleared.recentRoomsFirst, isTrue);
      final legacy = prefs.toJson()..remove('recentRoomsFirst');
      expect(AppPreferences.fromJson(legacy).recentRoomsFirst, isFalse);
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
