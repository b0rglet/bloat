import 'dart:async';

import 'package:bloat/app/bloat_app.dart';
import 'package:bloat/app/connected_account.dart';
import 'package:bloat/app/desktop_shell.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/app/settings_panel.dart';
import 'package:bloat/core/appearance.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/workspace.dart';
import 'package:bloat/features/account/account_panel.dart';
import 'package:bloat/features/auth/login_screen.dart';
import 'package:bloat/platform/app_preferences.dart';
import 'package:bloat/platform/quit_presentation.dart';
import 'package:bloat/platform/settings_menu.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'chat_controller_test.dart' show firstRoom;
import 'workspace_controller_test.dart' show WorkspaceTestBackend;
import 'support/generic_platform.dart';

class _Preferences extends AppPreferencesStore {
  AppPreferences? saved = const AppPreferences();
  Completer<AppPreferences?>? pendingRead;
  final writes = <AppPreferences>[];

  @override
  Future<AppPreferences?> read() async {
    if (pendingRead case final pending?) return pending.future;
    return saved;
  }

  @override
  Future<void> write(AppPreferences value) async {
    writes.add(value);
    saved = value;
  }
}

class _Backend extends WorkspaceTestBackend {
  _Backend(this.userId, {WorkspaceSnapshot? workspace, this.space})
    : super(workspace ?? WorkspaceSnapshot(selectedRoomId: firstRoom.id));

  @override
  final String userId;
  final ChatRoom? space;

  @override
  Stream<RoomListUpdate> watchRooms() => space == null
      ? super.watchRooms()
      : Stream.value(
          RoomListUpdate(
            rooms: [firstRoom, space!],
            status: ConnectionStatus.online,
          ),
        );

  @override
  Stream<TimelineBatch> watchTimeline(String roomId, int subscriptionId) =>
      Stream.value(
        TimelineBatch(
          subscriptionId: subscriptionId,
          sequence: 0,
          messages: [
            ChatMessage(
              id: 'message',
              senderId: '@peer:test',
              senderName: 'Peer',
              body: 'Conversation for $userId',
              timestamp: DateTime(2026),
            ),
          ],
        ),
      );
}

class _GatedQuit extends QuitPresentation {
  final request = Completer<bool>();
  @override
  Future<bool> isUserInitiated() => request.future;
}

Future<bool> _nativeSettings(WidgetTester tester) async {
  ByteData? response;
  await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
    'dev.slopbot.bloat/settings',
    const StandardMethodCodec().encodeMethodCall(const MethodCall('show')),
    (data) => response = data,
  );
  await tester.pump();
  return const StandardMethodCodec().decodeEnvelope(response!) as bool;
}

Future<void> _settingsShortcut(WidgetTester tester) async {
  final modifier = defaultTargetPlatform == TargetPlatform.macOS
      ? LogicalKeyboardKey.metaLeft
      : LogicalKeyboardKey.controlLeft;
  await tester.sendKeyDownEvent(modifier);
  await tester.sendKeyEvent(LogicalKeyboardKey.comma);
  await tester.sendKeyUpEvent(modifier);
  await tester.pumpAndSettle();
}

DesktopShell _shell(WidgetTester tester) =>
    tester.widget<DesktopShell>(find.byType(DesktopShell));

void main() {
  useGenericPlatform();
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final credentialChannels = <MethodChannel>[];

  setUp(() {
    // Login's native controls are incidental to menu routing. These tests never
    // read, fill, or authenticate through the native credential bridge.
    messenger.setMockMethodCallHandler(SystemChannels.platform_views, (
      call,
    ) async {
      if (call.method == 'create') {
        final arguments = call.arguments as Map;
        final channel = MethodChannel(
          '${arguments['viewType']}/${arguments['id']}',
        );
        credentialChannels.add(channel);
        messenger.setMockMethodCallHandler(channel, (_) async => null);
      }
      return null;
    });
  });

  tearDown(() {
    for (final channel in credentialChannels) {
      messenger.setMockMethodCallHandler(channel, null);
    }
    credentialChannels.clear();
    messenger.setMockMethodCallHandler(SystemChannels.platform_views, null);
  });

  void prepare(WidgetTester tester) {
    tester.view.physicalSize = const Size(1180, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
    });
  }

  genericTestWidgets(
    'native settings handler preserves the replacement owner',
    (tester) async {
      final first = SettingsMenu();
      final second = SettingsMenu();
      addTearDown(first.dispose);
      addTearDown(second.dispose);
      var allowed = false;
      first.attach(() => allowed);
      expect(await _nativeSettings(tester), isFalse);
      allowed = true;
      expect(await _nativeSettings(tester), isTrue);
      second.attach(() => false);
      first.dispose();
      expect(await _nativeSettings(tester), isFalse);
    },
  );

  genericTestWidgets(
    'login offers one settings route through the app menu and keyboard',
    (tester) async {
      prepare(tester);
      await tester.pumpWidget(
        BloatApp(
          preferencesStore: _Preferences(),
          loadAccounts: () async => [],
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(LoginScreen), findsOneWidget);
      expect(await _nativeSettings(tester), isTrue);
      await tester.pumpAndSettle();
      expect(find.byType(SettingsPanel), findsOneWidget);
      expect(await _nativeSettings(tester), isTrue);
      await _settingsShortcut(tester);
      expect(find.byType(SettingsPanel, skipOffstage: false), findsOneWidget);
      await tester.tap(find.text('Done'));
      await tester.pumpAndSettle();
      expect(find.byType(SettingsPanel, skipOffstage: false), findsNothing);
      await tester.tap(find.byType(BloatTextFormField).first);
      await _settingsShortcut(tester);
      expect(find.byType(SettingsPanel), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
    variant: TargetPlatformVariant({
      TargetPlatform.macOS,
      TargetPlatform.windows,
    }),
  );

  genericTestWidgets(
    'settings account selection preserves chat and appearance is global and saved',
    (tester) async {
      prepare(tester);
      final first = _Backend('@alice:test');
      final second = _Backend('@bob:test');
      final firstId = 'a' * 32, secondId = 'b' * 32;
      final preferences = _Preferences();
      await tester.pumpWidget(
        BloatApp(
          preferencesStore: preferences,
          loadAccounts: () async => [
            AccountRestoreRequest(
              id: firstId,
              userId: first.userId,
              restore: () async => first,
            ),
            AccountRestoreRequest(
              id: secondId,
              userId: second.userId,
              restore: () async => second,
            ),
          ],
        ),
      );
      await tester.pumpAndSettle();
      final navigation = _shell(tester).navigation!;
      final owner = _shell(tester).controller;
      expect(owner.backend, same(first));
      owner.saveDraft(firstRoom.id, 'Keep this draft with Alice');
      expect(await _nativeSettings(tester), isTrue);
      await tester.pumpAndSettle();
      expect(owner.conversationObscured.value, isTrue);
      await tester.tap(find.text('Accounts'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('settings-account')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(ValueKey('settings-account-$secondId')));
      await tester.pumpAndSettle();
      expect(
        tester.widget<AccountContent>(find.byType(AccountContent)).backend,
        same(second),
      );
      expect(navigation.activeAccountId, firstId);
      expect(_shell(tester).controller, same(owner));
      expect(owner.draftFor(firstRoom.id), 'Keep this draft with Alice');

      await tester.tap(find.text('Appearance'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Orange'));
      await tester.pump();
      expect(_shell(tester).appearance.palette, BloatPalette.orange);
      expect(
        BloatTheme.of(tester.element(find.byType(DesktopShell)))
            .preferences
            .palette,
        BloatPalette.orange,
      );
      await tester.pump(const Duration(milliseconds: 250));
      expect(preferences.writes.last.appearance.palette, BloatPalette.orange);
      expect(preferences.writes.last.selectedAccountId, firstId);
      await tester.tap(find.text('Done'));
      await tester.pumpAndSettle();
      expect(owner.conversationObscured.value, isFalse);
      navigation.selectAccount(secondId);
      await tester.pumpAndSettle();
      expect(_shell(tester).controller.backend, same(second));
      expect(_shell(tester).appearance.palette, BloatPalette.orange);
      expect(tester.takeException(), isNull);
    },
  );

  genericTestWidgets(
    'settings waits for legacy workspace migration and preserves its layout',
    (tester) async {
      prepare(tester);
      const space = ChatRoom(
        id: '!legacy-space:test',
        name: 'Saved Space',
        isSpace: true,
        spaceChildren: ['!first:test'],
      );
      final accountId = 'a' * 32;
      final preferences = _Preferences()..saved = null;
      final restored = Completer<_Backend?>();
      final backend = _Backend(
        '@legacy:test',
        space: space,
        workspace: WorkspaceSnapshot(
          selectedRoomId: firstRoom.id,
          selectedSpaceId: space.id,
          usernameWidth: 208,
          sidebarWidth: 332,
          appearance: const AppearancePreferences(palette: BloatPalette.green),
        ),
      );
      await tester.pumpWidget(
        BloatApp(
          preferencesStore: preferences,
          loadAccounts: () async => [
            AccountRestoreRequest(
              id: accountId,
              userId: backend.userId,
              restore: () => restored.future,
            ),
          ],
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.text(backend.userId), findsOneWidget);
      expect(await _nativeSettings(tester), isFalse);
      expect(find.byType(SettingsPanel), findsNothing);
      expect(preferences.writes, isEmpty);

      restored.complete(backend);
      await tester.pumpAndSettle();
      expect(_shell(tester).usernameWidth, 208);
      expect(_shell(tester).sidebarWidth, 332);
      expect(_shell(tester).navigation!.selectedSpace, (
        accountId: accountId,
        spaceId: space.id,
      ));
      expect(await _nativeSettings(tester), isTrue);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Orange'));
      await tester.pump(const Duration(milliseconds: 250));
      expect(preferences.writes.last.appearance.palette, BloatPalette.orange);
      expect(preferences.writes.last.usernameWidth, 208);
      expect(preferences.writes.last.sidebarWidth, 332);
      expect(preferences.writes.last.selectedSpaceAccountId, accountId);
      expect(preferences.writes.last.selectedSpaceId, space.id);
      expect(tester.takeException(), isNull);
    },
  );

  genericTestWidgets(
    'settings cannot overwrite unread or failed preferences and opens after retry',
    (tester) async {
      prepare(tester);
      final pending = Completer<AppPreferences?>();
      final preferences = _Preferences()..pendingRead = pending;
      var catalogs = 0;
      await tester.pumpWidget(
        BloatApp(
          preferencesStore: preferences,
          loadAccounts: () async {
            catalogs++;
            return [];
          },
        ),
      );
      await tester.pump();
      expect(await _nativeSettings(tester), isFalse);
      expect(find.byType(SettingsPanel), findsNothing);
      expect(catalogs, 0);
      expect(preferences.writes, isEmpty);
      pending.completeError(
        const ChatFailure('Saved preferences are unavailable.'),
      );
      await tester.pumpAndSettle();
      expect(await _nativeSettings(tester), isFalse);
      expect(find.byType(SettingsPanel), findsNothing);
      expect(preferences.writes, isEmpty);
      preferences.pendingRead = null;
      preferences.saved = const AppPreferences(
        appearance: AppearancePreferences(palette: BloatPalette.green),
      );
      await tester.tap(find.text('Retry'));
      await tester.pumpAndSettle();
      expect(catalogs, 1);
      expect(await _nativeSettings(tester), isTrue);
      await tester.pumpAndSettle();
      expect(find.byType(SettingsPanel), findsOneWidget);
      expect(
        BloatTheme.of(tester.element(find.byType(SettingsPanel)))
            .preferences
            .palette,
        BloatPalette.green,
      );
      expect(tester.takeException(), isNull);
    },
  );

  genericTestWidgets('settings requests are declined while quit owns the app', (
    tester,
  ) async {
    prepare(tester);
    final quit = _GatedQuit();
    final preferences = _Preferences();
    await tester.pumpWidget(
      BloatApp(
        loadAccounts: () async => [],
        preferencesStore: preferences,
        quitPresentation: quit,
      ),
    );
    await tester.pumpAndSettle();
    expect(await _nativeSettings(tester), isTrue);
    await tester.pumpAndSettle();
    final exit = messenger.handlePlatformMessage(
      'flutter/platform',
      const JSONMethodCodec().encodeMethodCall(
        const MethodCall('System.requestAppExit'),
      ),
      (_) {},
    );
    await tester.pump();
    expect(await _nativeSettings(tester), isFalse);
    expect(find.byType(SettingsPanel, skipOffstage: false), findsOneWidget);
    await tester.tap(find.text('Orange'), warnIfMissed: false);
    await tester.pump();
    expect(
      BloatTheme.of(tester.element(find.byType(SettingsPanel)))
          .preferences
          .palette,
      BloatPalette.dark,
    );
    expect(preferences.writes, isEmpty);
    quit.request.complete(false);
    await tester.pumpAndSettle();
    await exit;
    expect(tester.takeException(), isNull);
  });
}
