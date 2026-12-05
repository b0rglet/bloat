import 'dart:async';
import 'dart:ui' as ui;

import 'package:bloat/app/appearance_panel.dart';
import 'package:bloat/app/bloat_app.dart';
import 'package:bloat/app/connected_account.dart';
import 'package:bloat/app/desktop_shell.dart';
import 'package:bloat/app/glass_widgets.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/app/settings_panel.dart';
import 'package:bloat/core/account_backend.dart';
import 'package:bloat/core/appearance.dart';
import 'package:bloat/core/conversation_cache.dart';
import 'package:bloat/core/message_history_backend.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/preview_backend.dart';
import 'package:bloat/core/profile_time_zones.dart';
import 'package:bloat/core/warm_rooms_backend.dart';
import 'package:bloat/features/account/account_panel.dart';
import 'package:bloat/platform/app_preferences.dart';
import 'package:bloat/platform/quit_presentation.dart';
import 'package:bloat/platform/time_zones.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_app_windows.dart';
import 'support/generic_platform.dart';

/// Where a pointer reaches a shown sender name [name], not one scrolled
/// under the window's bars.
Offset _reachableName(WidgetTester tester, String name) {
  final names = find.text(name);
  for (var i = 0; i < names.evaluate().length; i++) {
    final at = tester.getCenter(names.at(i));
    final target = tester.renderObject(names.at(i));
    if (tester.hitTestOnBinding(at).path.any((hit) => hit.target == target)) {
      return at;
    }
  }
  throw StateError('No reachable $name');
}

class _Rules implements TimeZoneRules {
  @override
  bool supported = true;
  String zone = 'Europe/Berlin';
  @override
  Future<String?> current() async => zone;
  @override
  Future<Duration?> offsetAt(String zone, DateTime instant) async =>
      zone == 'Asia/Tokyo' ? const Duration(hours: 9) : null;
}

class _Account extends PreviewBackend
    implements
        AccountBackend,
        WarmRoomsBackend,
        DeletedMessagesBackend,
        ProfileTimeZoneBackend {
  _Account(this.userId);

  /// Each zone shared, null when one was removed.
  final sharedZones = <String?>[];

  /// Other people's zones read.
  final zoneLookups = <String>[];

  /// This account's zone on the server.
  String? profileZone;
  bool failRemoval = false;
  @override
  Future<void> setProfileTimeZone(String? zone) async {
    if (zone == null && failRemoval) throw StateError('offline');
    sharedZones.add(zone);
    profileZone = zone;
  }

  @override
  Future<String?> profileTimeZone(String userId) async {
    if (userId == this.userId) return profileZone;
    zoneLookups.add(userId);
    return 'Asia/Tokyo';
  }

  @override
  final String userId;
  final warmRooms = <int>[];
  @override
  Future<void> setWarmRooms(int rooms) async => warmRooms.add(rooms);

  /// Each setting applied, with the number of syncs started before it.
  final keepDeleted = <(bool, int)>[];
  bool failErase = false;
  @override
  Future<void> setKeepDeletedMessages(bool keep) async {
    keepDeleted.add((keep, starts));
    if (!keep && failErase) throw const ChatFailure('Storage unavailable.');
  }

  @override
  final ValueNotifier<String?> accountWarning = ValueNotifier<String?>(null);
  Future<SecurityInfo>? nextSecurity;
  int starts = 0, shutdowns = 0;
  final recovered = <String>[];

  SecurityInfo get security => SecurityInfo(
    deviceId: userId,
    verified: true,
    recovery: 'enabled',
    backup: 'enabled',
    hasIdentity: true,
  );

  @override
  Stream<RoomListUpdate> watchRooms() {
    starts++;
    return super.watchRooms();
  }

  @override
  Future<SecurityInfo> securityStatus() async {
    final next = nextSecurity;
    nextSecurity = null;
    return next == null ? security : await next;
  }

  @override
  Future<void> recoverKeys(String key) async => recovered.add(key);
  @override
  Future<String> enableRecovery() => throw UnimplementedError();
  @override
  Future<VerificationSession> requestVerification() =>
      throw UnimplementedError();
  @override
  Future<void> shutdown() async {
    shutdowns++;
    await super.shutdown();
  }
}

class _Preferences extends AppPreferencesStore {
  bool failWrites = false;
  AppPreferences? saved;
  Future<AppPreferences?> Function()? nextRead;
  int writes = 0;

  @override
  Future<AppPreferences?> read() async {
    final read = nextRead;
    nextRead = null;
    return read == null ? saved : await read();
  }

  @override
  Future<void> write(AppPreferences value) async {
    if (failWrites) throw const ChatFailure('Fixture storage unavailable.');
    writes++;
    saved = value;
  }
}

class _RestoringAccount extends _Account implements CheckedShutdownBackend {
  _RestoringAccount(super.userId);
  final commit = Completer<void>();
  @override
  Future<void> prepareShutdownChecked() async {}
  @override
  Future<void> commitShutdown() => commit.future;
  @override
  Future<void> cancelShutdown() async {}
}

class _ReopenPresentation extends QuitPresentation {
  VoidCallback? reopen;
  @override
  void attach(VoidCallback onReopen) => reopen = onReopen;
  @override
  void dispose() => reopen = null;
  @override
  Future<bool> isUserInitiated() async => false;
  @override
  Future<void> begin() async {}
  @override
  Future<void> finish() async {}
}

Future<void> _advanceRestore(WidgetTester tester) async {
  for (var i = 0; i < 12; i++) {
    await tester.pump(const Duration(milliseconds: 10));
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
  }
}

Future<void> _failReopen(
  WidgetTester tester,
  _RestoringAccount account,
  _Preferences preferences,
  _ReopenPresentation presentation,
) async {
  preferences.nextRead = () async =>
      throw const ChatFailure('Saved preferences could not be opened.');
  final exiting = tester.binding.handleRequestAppExit();
  await tester.pump();
  presentation.reopen!();
  account.commit.complete();
  await _advanceRestore(tester);
  expect(await exiting, ui.AppExitResponse.cancel);
}

Future<FakeAppWindows?> _showRestoringSettings(
  WidgetTester tester, {
  required bool native,
  required _RestoringAccount account,
  required _Preferences preferences,
  required _ReopenPresentation presentation,
  required Future<List<AccountRestoreRequest>> Function() loadAccounts,
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(1180, 780);
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final windows = native ? FakeAppWindows(tester.view) : null;
  addTearDown(() async {
    await tester.pumpWidget(
      native ? const ViewCollection(views: []) : const SizedBox(),
      wrapWithView: !native,
    );
    await tester.pumpAndSettle();
    account.accountWarning.dispose();
  });
  await tester.pumpWidget(
    BloatApp(
      initialBackend: account,
      windows: windows,
      preferencesStore: preferences,
      quitPresentation: presentation,
      loadAccounts: loadAccounts,
    ),
    wrapWithView: !native,
  );
  await tester.pumpAndSettle();
  expect(await _nativeSettings(tester), isTrue);
  return windows;
}

class _QuitPresentation extends QuitPresentation {
  final decision = Completer<bool>();

  @override
  Future<bool> isUserInitiated() => decision.future;
}

DesktopShell _shell(WidgetTester tester) =>
    tester.widget<DesktopShell>(find.byType(DesktopShell));
Finder _insideSettings(Finder matching) =>
    find.descendant(of: find.byType(SettingsPanel), matching: matching);

SettingsPanelState _panel(WidgetTester tester) =>
    tester.state<SettingsPanelState>(find.byType(SettingsPanel));

Future<void> _selectSettingsAccount(WidgetTester tester, String id) async {
  await tester.tap(_insideSettings(find.text('Accounts')));
  await tester.pumpAndSettle();
  await tester.tap(find.byKey(const ValueKey('settings-account')));
  await tester.pumpAndSettle();
  await tester.tap(find.byKey(ValueKey('settings-account-$id')));
  await tester.pumpAndSettle();
}

Finder _chromeButton(String tooltip) => find.byWidgetPredicate(
  (widget) => widget is BloatIconButton && widget.tooltip == tooltip,
);

Future<bool> _nativeSettings(WidgetTester tester) async {
  ByteData? response;
  await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
    'dev.slopbot.bloat/settings',
    const StandardMethodCodec().encodeMethodCall(const MethodCall('show')),
    (value) => response = value,
  );
  await tester.pumpAndSettle();
  return const StandardMethodCodec().decodeEnvelope(response!) as bool;
}

Future<FakeAppWindows> _show(
  WidgetTester tester,
  List<_Account> accounts, {
  AppPreferencesStore? preferences,
  QuitPresentation quitPresentation = const QuitPresentation(),
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(1180, 780);
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final windows = FakeAppWindows(tester.view);
  addTearDown(() async {
    await tester.pumpWidget(
      const ViewCollection(views: []),
      wrapWithView: false,
    );
    await tester.pumpAndSettle();
    for (final account in accounts) {
      account.accountWarning.dispose();
    }
  });
  await tester.pumpWidget(
    BloatApp(
      initialBackends: accounts,
      windows: windows,
      preferencesStore: preferences,
      quitPresentation: quitPresentation,
    ),
    wrapWithView: false,
  );
  await tester.pumpAndSettle();
  final owner = _shell(tester).controller;
  await owner.selectRoom(
    owner.rooms.value.firstWhere((room) => room.name == 'General'),
  );
  await tester.pumpAndSettle();
  return windows;
}

void main() {
  useGenericPlatform();
  genericTestWidgets(
    'memory pressure releases cached chats and Settings can disable caching',
    (tester) async {
      final preferences = _Preferences();
      final account = _Account('@alex:test');
      await _show(tester, [account], preferences: preferences);
      // The default 1 GiB keeps ten rooms' live history loaded.
      expect(account.warmRooms.last, 10);
      final chat = _shell(tester).controller;
      final first = chat.selection.value!;
      final next = chat.rooms.value.firstWhere(
        (r) => !r.isSpace && r.id != first.id,
      );
      await chat.selectRoom(next);
      await tester.pumpAndSettle();
      expect(chat.conversationCache.estimatedBytes, greaterThan(0));
      tester.binding.handleMemoryPressure();
      expect(chat.conversationCache.estimatedBytes, 0);
      await chat.selectRoom(first);
      await tester.pumpAndSettle();
      expect(chat.conversationCache.estimatedBytes, greaterThan(0));

      expect(await _nativeSettings(tester), isTrue);
      await tester.tap(_insideSettings(find.text('Appearance')));
      await tester.pumpAndSettle();
      final limit = _insideSettings(find.text('1 GiB'));
      await tester.ensureVisible(limit);
      await tester.tap(limit);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Off').last);
      await tester.pumpAndSettle();
      await tester.pump(const Duration(milliseconds: 300));
      expect(
        preferences.saved!.appearance.conversationCacheLimit,
        ConversationCacheLimit.off,
      );
      expect(chat.conversationCache.estimatedBytes, 0);
      // Without copies, each account still keeps three live rooms.
      expect(account.warmRooms.last, 3);
      await chat.selectRoom(next);
      await tester.pumpAndSettle();
      expect(chat.conversationCache.estimatedBytes, 0);
    },
  );

  genericTestWidgets(
    'Show deleted messages is off, reaches every account before its sync, and saves',
    (tester) async {
      final preferences = _Preferences();
      final alex = _Account('@alex:test'), sam = _Account('@sam:test');
      await _show(tester, [alex, sam], preferences: preferences);
      // Off by default, which also erases anything an earlier run kept, and
      // applied before each account's first sync.
      for (final account in [alex, sam]) {
        expect(account.keepDeleted.first, (false, 0));
      }
      expect(await _nativeSettings(tester), isTrue);
      await tester.tap(_insideSettings(find.text('Appearance')));
      await tester.pumpAndSettle();
      final toggle = _insideSettings(
        find.byKey(const ValueKey('show-deleted-messages')),
      );
      await tester.ensureVisible(toggle);
      expect(
        _insideSettings(find.textContaining('on this device only')),
        findsOneWidget,
      );
      expect(
        _insideSettings(find.textContaining('Turning this off erases')),
        findsOneWidget,
      );
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      await tester.pump(const Duration(milliseconds: 300));
      expect(preferences.saved!.appearance.showDeletedMessages, isTrue);
      expect(alex.keepDeleted.last.$1, isTrue);
      expect(sam.keepDeleted.last.$1, isTrue);
      final chat = _shell(tester).controller;
      await chat.selectRoom(
        chat.rooms.value.firstWhere(
          (r) => !r.isSpace && r.id != chat.selection.value!.id,
        ),
      );
      await tester.pumpAndSettle();
      expect(chat.conversationCache.estimatedBytes, greaterThan(0));
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      await tester.pump(const Duration(milliseconds: 300));
      expect(preferences.saved!.appearance.showDeletedMessages, isFalse);
      expect(alex.keepDeleted.last.$1, isFalse);
      // Cached rooms could hold kept text, so turning it off drops them.
      expect(chat.conversationCache.estimatedBytes, 0);
      expect(
        _insideSettings(
          find.byKey(const ValueKey('unerased-deleted-messages')),
        ),
        findsNothing,
      );

      // An erase that fails says so, and is tried again when the app
      // returns until it works.
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      sam.failErase = true;
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      await tester.pump(const Duration(milliseconds: 300));
      expect(
        _insideSettings(
          find.textContaining('could not be erased from one account'),
        ),
        findsOneWidget,
      );
      sam.failErase = false;
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(sam.keepDeleted.last.$1, isFalse);
      expect(
        _insideSettings(
          find.byKey(const ValueKey('unerased-deleted-messages')),
        ),
        findsNothing,
      );
    },
  );

  genericTestWidgets(
    'Share my time zone is off, shares this zone with every account, and removes it',
    (tester) async {
      final rules = _Rules();
      timeZoneRules = rules;
      addTearDown(() {
        timeZoneRules = const SystemTimeZoneRules();
        profileTimeZones.clear();
      });
      final preferences = _Preferences();
      final alex = _Account('@alex:test'), sam = _Account('@sam:test');
      await _show(tester, [alex, sam], preferences: preferences);
      // Off, it shares nothing and leaves alone any zone another client set.
      expect(alex.sharedZones, isEmpty);
      expect(sam.sharedZones, isEmpty);

      // Pointing at a name shows only the name and ID while it is off.
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: _reachableName(tester, 'Maya'));
      addTearDown(mouse.removePointer);
      await tester.pump(const Duration(milliseconds: 600));
      expect(find.textContaining('@maya:local.preview'), findsOneWidget);
      expect(find.textContaining('Local time'), findsNothing);
      expect(alex.zoneLookups, isEmpty);
      await mouse.moveTo(Offset.zero);
      await tester.pump();

      expect(await _nativeSettings(tester), isTrue);
      await tester.tap(_insideSettings(find.text('Appearance')));
      await tester.pumpAndSettle();
      final toggle = _insideSettings(
        find.byKey(const ValueKey('share-time-zone')),
      );
      await tester.ensureVisible(toggle);
      expect(
        _insideSettings(find.textContaining('anyone who can see your profile')),
        findsOneWidget,
      );
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      await tester.pump(const Duration(milliseconds: 300));
      expect(preferences.saved!.appearance.shareTimeZone, isTrue);
      expect(alex.sharedZones, ['Europe/Berlin']);
      expect(sam.sharedZones, ['Europe/Berlin']);
      // What was shared is saved, so it is removed even after a restart.
      expect(preferences.saved!.timeZoneShares.values, [
        'Europe/Berlin',
        'Europe/Berlin',
      ]);

      // A move to another zone is shared when the app comes back.
      rules.zone = 'America/Chicago';
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(alex.sharedZones.last, 'America/Chicago');
      // An unchanged zone is not sent again.
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(alex.sharedZones, hasLength(2));

      // Now a sender's name shows their local time, read once per hour.
      await mouse.moveTo(_reachableName(tester, 'Maya'));
      await tester.pump(const Duration(milliseconds: 600));
      expect(
        find.textContaining(
          RegExp(r'Local time (\w{3} )?\d{2}:\d{2} \(Asia/Tokyo, UTC\+09:00\)'),
        ),
        findsOneWidget,
      );
      expect(alex.zoneLookups, ['@maya:local.preview']);
      await mouse.moveTo(Offset.zero);
      await tester.pump();
      await mouse.moveTo(_reachableName(tester, 'Maya'));
      await tester.pump(const Duration(milliseconds: 600));
      expect(alex.zoneLookups, hasLength(1));
      await mouse.moveTo(Offset.zero);
      await tester.pump();

      // A removal that fails is kept, shown, and tried again.
      alex.failRemoval = true;
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      await tester.pump(const Duration(milliseconds: 300));
      expect(preferences.saved!.appearance.shareTimeZone, isFalse);
      expect(alex.profileZone, 'America/Chicago');
      expect(sam.sharedZones.last, isNull);
      expect(preferences.saved!.timeZoneShares, hasLength(1));
      expect(
        _insideSettings(
          find.textContaining('still on the profile of one account'),
        ),
        findsOneWidget,
      );
      alex.failRemoval = false;
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      await tester.pump(const Duration(milliseconds: 300));
      expect(alex.sharedZones.last, isNull);
      expect(preferences.saved!.timeZoneShares, isEmpty);
      expect(
        _insideSettings(find.byKey(const ValueKey('time-zone-removals'))),
        findsNothing,
      );
    },
  );

  genericTestWidgets(
    'accounts share the live rooms the memory setting keeps, which it explains',
    (tester) async {
      final preferences = _Preferences();
      final alex = _Account('@alex:test'), sam = _Account('@sam:test');
      await _show(tester, [alex, sam], preferences: preferences);
      expect(alex.warmRooms.last, 5);
      expect(sam.warmRooms.last, 5);
      expect(await _nativeSettings(tester), isTrue);
      await tester.tap(_insideSettings(find.text('Appearance')));
      await tester.pumpAndSettle();
      final help = tester.widget<GlassTooltip>(
        _insideSettings(find.byKey(const ValueKey('conversation-cache-help'))),
      );
      expect(help.message, conversationCacheHelp);
      expect(help.message, contains('not memory set aside'));
      expect(help.message, contains('Images and files are cached on disk'));
      expect(
        _insideSettings(
          find.text('Your 10 most recent rooms stay fully loaded.'),
        ),
        findsOneWidget,
      );
      final limit = _insideSettings(find.text('1 GiB'));
      await tester.ensureVisible(limit);
      await tester.tap(limit);
      await tester.pumpAndSettle();
      expect(find.text('3 GiB'), findsOneWidget);
      await tester.tap(find.text('5 GiB').last);
      await tester.pumpAndSettle();
      await tester.pump(const Duration(milliseconds: 300));
      expect(
        preferences.saved!.appearance.conversationCacheLimit,
        ConversationCacheLimit.gib5,
      );
      expect(alex.warmRooms.last, 25);
      expect(sam.warmRooms.last, 25);
      expect(
        _insideSettings(
          find.text('Your 50 most recent rooms stay fully loaded.'),
        ),
        findsOneWidget,
      );
    },
  );

  for (final native in [false, true]) {
    genericTestWidgets(
      'retained ${native ? 'window' : 'dialog'} Settings cannot edit after failed reopen',
      (tester) async {
        final account = _RestoringAccount('@alice:test');
        final preferences = _Preferences();
        final presentation = _ReopenPresentation();
        await _showRestoringSettings(
          tester,
          native: native,
          account: account,
          preferences: preferences,
          presentation: presentation,
          loadAccounts: () async => [],
        );
        final panel = _panel(tester);
        await _failReopen(tester, account, preferences, presentation);
        expect(_panel(tester), same(panel));
        expect(
          find.text('Saved preferences could not be opened.'),
          findsOneWidget,
        );
        expect(find.byType(AppearanceContent), findsNothing);
        expect(
          tester
              .widget<BloatButton>(find.byKey(const ValueKey('settings-done')))
              .onPressed,
          isNotNull,
        );
        final writes = preferences.writes;
        await tester.pump(const Duration(milliseconds: 300));
        expect(preferences.writes, writes);
        if (native) {
          await tester.tap(find.byKey(const ValueKey('settings-done')));
        } else {
          // Quit temporarily excluded this retained route from focus. Focus
          // an available control again before exercising its Escape shortcut.
          await tester.tap(_insideSettings(find.text('Appearance')));
          await tester.pump();
          await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        }
        await tester.pumpAndSettle();
        expect(find.byType(SettingsPanel), findsNothing);
        const loaded = AppPreferences(
          appearance: AppearancePreferences(palette: BloatPalette.orange),
        );
        preferences.nextRead = () async => loaded;
        await tester.tap(find.text('Retry'));
        await _advanceRestore(tester);
        expect(await _nativeSettings(tester), isTrue);
        expect(
          tester
              .widget<AppearanceContent>(find.byType(AppearanceContent))
              .preferences
              .palette,
          BloatPalette.orange,
        );
        await tester.tap(_insideSettings(find.text('Green')));
        await tester.pump(const Duration(milliseconds: 250));
        expect(preferences.saved!.appearance.palette, BloatPalette.green);
      },
    );
  }

  genericTestWidgets(
    'retained Settings waits for retry preferences before allowing edits',
    (tester) async {
      final account = _RestoringAccount('@alice:test');
      final replacement = _Account(account.userId),
          second = _Account('@bob:test');
      addTearDown(() {
        replacement.accountWarning.dispose();
        second.accountWarning.dispose();
      });
      final preferences = _Preferences();
      final presentation = _ReopenPresentation();
      await _showRestoringSettings(
        tester,
        native: true,
        account: account,
        preferences: preferences,
        presentation: presentation,
        loadAccounts: () async => [
          for (final backend in [replacement, second])
            AccountRestoreRequest(
              id: backend.userId,
              userId: backend.userId,
              restore: () async => backend,
            ),
        ],
      );
      final panel = _panel(tester);
      await _failReopen(tester, account, preferences, presentation);
      final gate = Completer<AppPreferences?>();
      addTearDown(() {
        if (!gate.isCompleted) gate.complete(null);
      });
      preferences.nextRead = () => gate.future;
      final writes = preferences.writes;
      await tester.tap(find.text('Retry'));
      await _advanceRestore(tester);
      expect(_panel(tester), same(panel));
      expect(find.byType(AppearanceContent), findsNothing);
      expect(
        _insideSettings(find.textContaining('Opening saved preferences')),
        findsOneWidget,
      );
      expect(
        tester
            .widget<BloatButton>(find.byKey(const ValueKey('settings-done')))
            .onPressed,
        isNotNull,
      );
      await tester.tap(_insideSettings(find.text('Accounts')));
      await tester.pump();
      expect(_panel(tester).selectedSection, SettingsSection.accounts);
      await tester.tap(_insideSettings(find.text('Appearance')));
      await tester.pump(const Duration(milliseconds: 250));
      expect(preferences.writes, writes);
      const loaded = AppPreferences(
        appearance: AppearancePreferences(
          palette: BloatPalette.orange,
          messageTextSize: 17,
        ),
        grouped: false,
      );
      gate.complete(loaded);
      await _advanceRestore(tester);
      await tester.pumpAndSettle();
      final content = tester.widget<AppearanceContent>(
        find.byType(AppearanceContent),
      );
      expect(content.preferences.palette, BloatPalette.orange);
      expect(content.preferences.messageTextSize, 17);
      expect(content.groupedConversations, isFalse);
      expect(_panel(tester), same(panel));
      expect(_shell(tester).appearance.palette, BloatPalette.orange);
      await tester.tap(_insideSettings(find.text('Green')));
      await tester.tap(_insideSettings(find.text('Grouped by account')));
      await tester.pump(const Duration(milliseconds: 250));
      expect(preferences.saved!.appearance.palette, BloatPalette.green);
      expect(preferences.saved!.grouped, isTrue);
      expect(tester.takeException(), isNull);
    },
  );

  for (final restores in [false, true]) {
    genericTestWidgets(
      'absent preferences keep Settings unavailable until saved accounts ${restores ? 'restore' : 'are removed'}',
      (tester) async {
        final account = _RestoringAccount('@alice:test');
        final replacement = _Account(account.userId);
        addTearDown(replacement.accountWarning.dispose);
        final preferences = _Preferences();
        final presentation = _ReopenPresentation();
        final gate = Completer<_Account?>();
        addTearDown(() {
          if (!gate.isCompleted) gate.complete(null);
        });
        await _showRestoringSettings(
          tester,
          native: true,
          account: account,
          preferences: preferences,
          presentation: presentation,
          loadAccounts: () async => [
            AccountRestoreRequest(
              id: account.userId,
              userId: account.userId,
              restore: () => gate.future,
            ),
          ],
        );
        await _failReopen(tester, account, preferences, presentation);
        preferences.nextRead = () async => null;
        final writes = preferences.writes;
        await tester.tap(find.text('Retry'));
        await _advanceRestore(tester);
        expect(find.byType(AppearanceContent), findsNothing);
        expect(
          _insideSettings(find.textContaining('after a saved account opens')),
          findsOneWidget,
        );
        expect(
          tester
              .widget<BloatButton>(find.byKey(const ValueKey('settings-done')))
              .onPressed,
          isNotNull,
        );
        await tester.pump(const Duration(milliseconds: 250));
        expect(preferences.writes, writes);
        gate.complete(restores ? replacement : null);
        await _advanceRestore(tester);
        await tester.pumpAndSettle();
        expect(find.byType(AppearanceContent), findsOneWidget);
        await tester.tap(_insideSettings(find.text('Orange')));
        await tester.pump(const Duration(milliseconds: 250));
        expect(preferences.saved!.appearance.palette, BloatPalette.orange);
        expect(tester.takeException(), isNull);
      },
    );
  }

  genericTestWidgets(
    'generic account settings targets the active chat account',
    (tester) async {
      final first = _Account('@alice:test'), second = _Account('@bob:test');
      final windows = await _show(tester, [first, second]);
      expect(await _nativeSettings(tester), isTrue);
      await _selectSettingsAccount(tester, second.userId);
      expect(_panel(tester).selectedAccountId, second.userId);
      expect(_shell(tester).controller.backend, same(first));

      // This is the real generic sidebar button, which supplies no account ID.
      await tester.tap(_chromeButton('Account settings'));
      await tester.pumpAndSettle();
      expect(_panel(tester).selectedSection, SettingsSection.accounts);
      expect(
        tester.widget<AccountContent>(find.byType(AccountContent)).backend,
        same(first),
      );
      _shell(tester).onSettings!(SettingsSection.accounts, second.userId);
      await tester.pumpAndSettle();
      expect(
        tester.widget<AccountContent>(find.byType(AccountContent)).backend,
        same(second),
      );
      expect(_shell(tester).controller.backend, same(first));
      expect(windows.creations, 1);
      expect(first.starts, 1);
      expect(second.starts, 1);
    },
  );

  genericTestWidgets(
    'Cmd+, preserves the live section and account; Appearance is explicit',
    (tester) async {
      final first = _Account('@alice:test'), second = _Account('@bob:test');
      final windows = await _show(tester, [first, second]);
      expect(await _nativeSettings(tester), isTrue);
      await _selectSettingsAccount(tester, second.userId);
      final input = find.byKey(const ValueKey('message-input'));
      await tester.enterText(input, 'Keep the active account draft');
      await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.comma);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
      await tester.pumpAndSettle();
      expect(_panel(tester).selectedSection, SettingsSection.accounts);
      expect(_panel(tester).selectedAccountId, second.userId);
      expect(windows.creations, 1);
      expect(_shell(tester).controller.backend, same(first));
      expect(
        tester.widget<BloatTextField>(input).controller!.text,
        'Keep the active account draft',
      );

      await tester.tap(_chromeButton('Appearance'));
      await tester.pumpAndSettle();
      expect(_panel(tester).selectedSection, SettingsSection.appearance);
      expect(_panel(tester).selectedAccountId, second.userId);
    },
    variant: TargetPlatformVariant({TargetPlatform.macOS}),
  );

  genericTestWidgets(
    'an account request before the Settings first frame is retained',
    (tester) async {
      final first = _Account('@alice:test'), second = _Account('@bob:test');
      final windows = await _show(tester, [first, second]);
      _shell(tester).onSettings!(SettingsSection.appearance, null);
      await tester.idle();
      expect(windows.settingsOpen, isTrue);
      expect(find.byType(SettingsPanel), findsNothing);
      _shell(tester).onSettings!(SettingsSection.accounts, second.userId);
      expect(await _nativeSettings(tester), isTrue);
      expect(_panel(tester).selectedSection, SettingsSection.accounts);
      expect(_panel(tester).selectedAccountId, second.userId);
      expect(windows.creations, 1);
    },
  );

  genericTestWidgets(
    'generic Settings during a pending native bind preserves its target',
    (tester) async {
      final first = _Account('@alice:test'), second = _Account('@bob:test');
      final windows = await _show(tester, [first, second]);
      final gate = windows.bindGate = Completer<void>();
      _shell(tester).onSettings!(SettingsSection.accounts, second.userId);
      await tester.idle();
      expect(windows.settingsOpen, isFalse);
      expect(await _nativeSettings(tester), isTrue);
      expect(find.byType(SettingsPanel), findsNothing);
      gate.complete();
      await tester.pumpAndSettle();
      expect(_panel(tester).selectedSection, SettingsSection.accounts);
      expect(_panel(tester).selectedAccountId, second.userId);
      expect(windows.creations, 1);
    },
  );

  for (final beforeUnmount in [false, true]) {
    genericTestWidgets(
      'close/reopen retains a request ${beforeUnmount ? 'before' : 'after'} Settings unmount',
      (tester) async {
        final first = _Account('@alice:test'), second = _Account('@bob:test');
        final windows = await _show(tester, [first, second]);
        expect(await _nativeSettings(tester), isTrue);
        await _selectSettingsAccount(tester, second.userId);
        final oldPanel = _panel(tester);
        final hiding = windows.hideGate = Completer<void>();
        final releasing = windows.releaseGate = Completer<void>();
        final closing = windows.onCloseSettings!();
        await tester.idle();
        if (beforeUnmount) {
          _shell(tester).onSettings!(SettingsSection.accounts, first.userId);
        }
        hiding.complete();
        await tester.idle();
        await tester.pump();
        expect(find.byType(SettingsPanel), findsNothing);
        if (!beforeUnmount) {
          _shell(tester).onSettings!(SettingsSection.accounts, first.userId);
        }
        expect(await _nativeSettings(tester), isTrue);
        releasing.complete();
        await closing;
        await tester.pumpAndSettle();
        expect(_panel(tester), isNot(same(oldPanel)));
        expect(_panel(tester).selectedSection, SettingsSection.accounts);
        expect(_panel(tester).selectedAccountId, first.userId);
        expect(windows.creations, 2);
        expect(first.starts, 1);
        expect(second.starts, 1);
        expect(tester.takeException(), isNull);
      },
    );
  }

  for (final childRoute in [false, true]) {
    genericTestWidgets(
      '${childRoute ? 'child route' : 'busy account'} refuses a switch without replaying it on reopen',
      (tester) async {
        final first = _Account('@alice:test'), second = _Account('@bob:test');
        final windows = await _show(tester, [first, second]);
        expect(await _nativeSettings(tester), isTrue);
        await _selectSettingsAccount(tester, second.userId);
        Future<void>? child;
        Completer<SecurityInfo>? gate;
        if (childRoute) {
          child = showBloatDialog<void>(
            context: tester.element(find.byType(SettingsPanel)),
            builder: (_) => const BloatDialog(
              title: Text('Existing account operation'),
              content: Text('Keep this operation bound to its account.'),
            ),
          );
          await tester.pumpAndSettle();
        } else {
          gate = Completer<SecurityInfo>();
          second.nextSecurity = gate.future;
          final refresh = _insideSettings(
            _chromeButton('Refresh security status'),
          );
          await tester.ensureVisible(refresh);
          await tester.tap(refresh);
          await tester.pump();
          expect(_panel(tester).canDismiss, isFalse);
        }
        _shell(tester).onSettings!(SettingsSection.appearance, first.userId);
        await tester.pump();
        expect(_panel(tester).selectedSection, SettingsSection.accounts);
        expect(_panel(tester).selectedAccountId, second.userId);
        if (childRoute) {
          await windows.onCloseSettings!();
          await tester.pumpAndSettle();
          await child;
        } else {
          gate!.complete(second.security);
          await tester.pumpAndSettle();
        }
        await windows.onCloseSettings!();
        await tester.pumpAndSettle();
        expect(find.byType(SettingsPanel), findsNothing);
        expect(await _nativeSettings(tester), isTrue);
        expect(_panel(tester).selectedSection, SettingsSection.accounts);
        expect(_panel(tester).selectedAccountId, second.userId);
        expect(_shell(tester).controller.backend, same(first));
        expect(tester.takeException(), isNull);
      },
    );
  }

  genericTestWidgets('Settings shows and retries its failed preference save', (
    tester,
  ) async {
    final preferences = _Preferences();
    final windows = await _show(tester, [
      _Account('@alice:test'),
    ], preferences: preferences);
    await tester.pump(const Duration(milliseconds: 250));
    await tester.pumpAndSettle();
    expect(await _nativeSettings(tester), isTrue);
    await windows.hideMain();
    preferences.failWrites = true;
    await tester.tap(_insideSettings(find.text('Orange')));
    await tester.pump(const Duration(milliseconds: 250));
    await tester.pumpAndSettle();
    expect(_shell(tester).appearance.palette, BloatPalette.orange);
    expect(preferences.saved!.appearance.palette, isNot(BloatPalette.orange));
    final settingsView = find.byWidgetPredicate(
      (widget) =>
          widget is View && widget.view.viewId == windows.settingsViewId,
    );
    final retry = find.descendant(
      of: settingsView,
      matching: find.text(
        'App settings could not be saved. Check secure storage and retry. Tap to retry.',
      ),
    );
    expect(retry, findsOneWidget);
    preferences.failWrites = false;
    await tester.tap(retry);
    await tester.pumpAndSettle();
    expect(retry, findsNothing);
    expect(preferences.saved!.appearance.palette, BloatPalette.orange);
    expect(windows.mainVisible, isFalse);
    expect(tester.takeException(), isNull);
  });

  genericTestWidgets(
    'minimum Settings size keeps sections and Done accessible',
    (tester) async {
      final windows = await _show(tester, [_Account('@alice:test')]);
      expect(await _nativeSettings(tester), isTrue);
      windows.settings!.physicalSize = const Size(480, 420);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      final done = find.byKey(const ValueKey('settings-done'));
      final sections = find.byKey(const ValueKey('settings-section'));
      expect(done.hitTestable(), findsOneWidget);
      expect(sections.hitTestable(), findsOneWidget);
      await tester.ensureVisible(_insideSettings(find.text('Reduce motion')));
      await tester.pumpAndSettle();
      expect(done.hitTestable(), findsOneWidget);
      expect(sections.hitTestable(), findsOneWidget);
      await tester.tap(_insideSettings(find.text('Accounts')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(
        _insideSettings(find.text('Restore existing keys')),
      );
      await tester.pumpAndSettle();
      expect(done.hitTestable(), findsOneWidget);
      expect(sections.hitTestable(), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.tap(done);
      await tester.pumpAndSettle();
      expect(find.byType(SettingsPanel), findsNothing);
    },
  );

  genericTestWidgets('native Settings opens while main stays hidden', (
    tester,
  ) async {
    final account = _Account('@alice:test');
    final windows = await _show(tester, [account]);
    final owner = _shell(tester).controller;
    final input = find.byKey(const ValueKey('message-input'));
    await tester.enterText(input, 'Draft in hidden main');
    await windows.hideMain();

    expect(await _nativeSettings(tester), isTrue);
    expect(find.byType(SettingsPanel), findsOneWidget);
    expect(windows.mainVisible, isFalse);
    expect(windows.mainShows, 0);
    expect(await _nativeSettings(tester), isTrue);
    expect(windows.creations, 1);
    await windows.onCloseSettings!();
    await tester.pumpAndSettle();
    expect(windows.mainVisible, isFalse);
    expect(windows.mainShows, 0);

    await windows.showMain();
    expect(_shell(tester).controller, same(owner));
    expect(
      tester.widget<BloatTextField>(input).controller!.text,
      'Draft in hidden main',
    );
    expect(account.starts, 1);
    expect(account.shutdowns, 0);
    expect(tester.takeException(), isNull);
  });

  for (final revealFails in [false, true]) {
    genericTestWidgets(
      'failed Settings open permits retry when main reveal ${revealFails ? 'fails' : 'succeeds'}',
      (tester) async {
        final account = _Account('@alice:test');
        final windows = await _show(tester, [account]);
        final owner = _shell(tester).controller;
        await windows.hideMain();
        windows.failNextSettings = true;
        windows.failNextMain = revealFails;

        expect(await _nativeSettings(tester), isTrue);
        expect(find.byType(SettingsPanel), findsNothing);
        expect(windows.mainShows, 1);
        expect(windows.mainVisible, !revealFails);
        expect(
          find.text('Could not open the Settings window. Try again.'),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);

        expect(await _nativeSettings(tester), isTrue);
        expect(find.byType(SettingsPanel), findsOneWidget);
        expect(windows.creations, 1);
        expect(windows.showCalls, 2);
        expect(windows.mainShows, 1);
        expect(_shell(tester).controller, same(owner));
        expect(account.starts, 1);
        expect(account.shutdowns, 0);
        expect(tester.takeException(), isNull);
      },
    );
  }

  for (final keyboard in [false, true]) {
    genericTestWidgets(
      'rejected Settings ${keyboard ? 'Escape' : 'Done'} close preserves the view and permits retry',
      (tester) async {
        final first = _Account('@alice:test'), second = _Account('@bob:test');
        final windows = await _show(tester, [first, second]);
        expect(await _nativeSettings(tester), isTrue);
        await _selectSettingsAccount(tester, second.userId);
        final panel = _panel(tester);
        final viewId = windows.settingsViewId;
        final settingsView = find.byWidgetPredicate(
          (widget) => widget is View && widget.view.viewId == viewId,
        );
        final gate = windows.hideGate = Completer<void>();

        Future<void> close() async {
          if (keyboard) {
            await tester.sendKeyEvent(LogicalKeyboardKey.escape);
          } else {
            await tester.tap(find.byKey(const ValueKey('settings-done')));
          }
          await tester.pump();
        }

        await close();
        expect(windows.closeCalls, 1);
        expect(windows.settingsOpen, isTrue);
        gate.completeError(PlatformException(code: 'fixture-close-failed'));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(windows.settingsViewId, viewId);
        expect(_panel(tester), same(panel));
        expect(panel.selectedSection, SettingsSection.accounts);
        expect(panel.selectedAccountId, second.userId);
        expect(
          find.descendant(
            of: settingsView,
            matching: find.text(
              'Could not close the Settings window. Try again.',
            ),
          ),
          findsOneWidget,
        );
        expect(_shell(tester).controller.backend, same(first));
        expect(windows.mainShows, 0);

        windows.hideGate = null;
        if (!keyboard) {
          // The standard notice overlaps the footer and has its own close X.
          await tester.tap(
            find.descendant(
              of: settingsView,
              matching: find.byIcon(CupertinoIcons.xmark),
            ),
          );
          await tester.pumpAndSettle();
        }
        await close();
        await tester.pumpAndSettle();
        expect(windows.closeCalls, 2);
        expect(windows.settingsOpen, isFalse);
        expect(find.byType(SettingsPanel), findsNothing);
        expect(
          find.text('Could not close the Settings window. Try again.'),
          findsNothing,
        );
        expect(first.shutdowns, 0);
        expect(second.shutdowns, 0);
        expect(tester.takeException(), isNull);
      },
    );
  }

  for (final quitting in [false, true]) {
    genericTestWidgets(
      'rejected Settings close after ${quitting ? 'quit begins' : 'app disposal'} has no late notice',
      (tester) async {
        final presentation = _QuitPresentation();
        final windows = await _show(tester, [
          _Account('@alice:test'),
        ], quitPresentation: presentation);
        expect(await _nativeSettings(tester), isTrue);
        final gate = windows.hideGate = Completer<void>();
        await tester.tap(find.byKey(const ValueKey('settings-done')));
        await tester.pump();
        expect(windows.closeCalls, 1);
        Future<ui.AppExitResponse>? exit;
        if (quitting) {
          exit = tester.binding.handleRequestAppExit();
          await tester.pump();
          expect(find.byType(SettingsPanel), findsOneWidget);
        } else {
          await tester.pumpWidget(
            const ViewCollection(views: []),
            wrapWithView: false,
          );
        }
        gate.completeError(PlatformException(code: 'fixture-close-failed'));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(
          find.text('Could not close the Settings window. Try again.'),
          findsNothing,
        );
        presentation.decision.complete(true);
        await tester.pumpAndSettle();
        if (exit != null) expect(await exit, ui.AppExitResponse.exit);
      },
    );
  }

  genericTestWidgets(
    'Settings has its own view and navigator while chat remains live',
    (tester) async {
      final first = _Account('@alice:test'), second = _Account('@bob:test');
      final windows = await _show(tester, [first, second]);
      final owner = _shell(tester).controller;
      final navigation = _shell(tester).navigation!;
      final input = find.byKey(const ValueKey('message-input'));
      await tester.enterText(input, 'Keep my main-window draft');
      expect(await _nativeSettings(tester), isTrue);
      expect(find.byType(BloatApplication), findsNWidgets(2));
      final mainContext = tester.element(find.byType(DesktopShell));
      final settingsContext = tester.element(find.byType(SettingsPanel));
      expect(View.of(mainContext).viewId, tester.view.viewId);
      expect(View.of(settingsContext).viewId, windows.settingsViewId);
      expect(
        Navigator.of(settingsContext),
        isNot(same(Navigator.of(mainContext))),
      );
      expect(owner.conversationObscured.value, isFalse);
      expect(
        tester.widget<SettingsPanel>(find.byType(SettingsPanel)).standalone,
        isTrue,
      );
      final panel = tester.state<SettingsPanelState>(
        find.byType(SettingsPanel),
      );
      expect(await _nativeSettings(tester), isTrue);
      expect(
        tester.state<SettingsPanelState>(find.byType(SettingsPanel)),
        same(panel),
      );
      expect(windows.creations, 1);

      await tester.tap(_insideSettings(find.text('Accounts')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('settings-account')));
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(ValueKey('settings-account-${second.userId}')),
      );
      await tester.pumpAndSettle();
      expect(
        tester.widget<AccountContent>(find.byType(AccountContent)).backend,
        same(second),
      );
      expect(navigation.activeAccountId, first.userId);
      expect(_shell(tester).controller, same(owner));
      await tester.tap(_insideSettings(find.text('Appearance')));
      await tester.pumpAndSettle();
      await tester.tap(_insideSettings(find.text('Orange')));
      await tester.pumpAndSettle();
      expect(_shell(tester).appearance.palette, BloatPalette.orange);
      expect(
        BloatTheme.of(settingsContext).preferences.palette,
        BloatPalette.orange,
      );
      expect(
        windows.appearances.last.backgroundArgb,
        bloatGlassTheme(
          const AppearancePreferences(palette: BloatPalette.orange),
        ).palette.material.toARGB32(),
      );

      await windows.onCloseSettings!();
      await tester.pumpAndSettle();
      expect(find.byType(SettingsPanel), findsNothing);
      expect(windows.closeCalls, 1);
      expect(
        tester.widget<BloatTextField>(input).controller!.text,
        'Keep my main-window draft',
      );
      expect(owner.conversationObscured.value, isFalse);
      expect(first.shutdowns, 0);
      expect(second.shutdowns, 0);
      expect(await _nativeSettings(tester), isTrue);
      expect(windows.creations, 2);
      expect(_shell(tester).controller, same(owner));
      expect(first.starts, 1);
      expect(second.starts, 1);
      expect(
        tester.widget<BloatTextField>(input).controller!.text,
        'Keep my main-window draft',
      );
      expect(tester.takeException(), isNull);
    },
  );

  genericTestWidgets(
    'removing an account from main chat clears its open Settings recovery form',
    (tester) async {
      final first = _Account('@alice:test'), second = _Account('@bob:test');
      final windows = await _show(tester, [first, second]);
      expect(await _nativeSettings(tester), isTrue);
      await tester.tap(_insideSettings(find.text('Accounts')));
      await tester.pumpAndSettle();
      final restore = _insideSettings(find.text('Restore existing keys'));
      await tester.ensureVisible(restore);
      await tester.tap(restore);
      // AccountContent remains busy beneath its active recovery dialog.
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 150));
      expect(find.text('Restore encryption keys'), findsOneWidget);
      final recoveryInput = find.byWidgetPredicate(
        (widget) =>
            widget is BloatTextField &&
            widget.label == 'Recovery key or passphrase',
      );
      await tester.enterText(recoveryInput, 'fixture-old-account-recovery-key');

      await tester.runAsync(
        () => _shell(tester).onLogoutAccount!(first.userId),
      );
      await tester.pumpAndSettle();
      expect(find.text('Restore encryption keys'), findsNothing);
      expect(find.byType(SettingsPanel), findsOneWidget);
      expect(
        tester.widget<AccountContent>(find.byType(AccountContent)).backend,
        same(second),
      );
      expect(first.recovered, isEmpty);
      expect(second.recovered, isEmpty);
      expect(windows.closeCalls, 0);
      expect(_shell(tester).controller.backend, same(second));
      expect(tester.takeException(), isNull);
    },
  );

  genericTestWidgets(
    'native close handles only the Settings child route and waits for busy account work',
    (tester) async {
      final account = _Account('@alice:test');
      final windows = await _show(tester, [account]);
      expect(await _nativeSettings(tester), isTrue);
      final owner = _shell(tester).controller;
      final nested = showBloatDialog<void>(
        context: tester.element(find.byType(SettingsPanel)),
        barrierDismissible: false,
        builder: (_) => const BloatDialog(
          title: Text('Settings child dialog'),
          content: Text('This belongs to the Settings navigator.'),
        ),
      );
      await tester.pumpAndSettle();
      expect(owner.conversationObscured.value, isFalse);
      await windows.onCloseSettings!();
      await tester.pumpAndSettle();
      await nested;
      expect(find.text('Settings child dialog'), findsNothing);
      expect(find.byType(SettingsPanel), findsOneWidget);
      expect(windows.closeCalls, 0);

      await tester.tap(_insideSettings(find.text('Accounts')));
      await tester.pumpAndSettle();
      final gate = Completer<SecurityInfo>();
      account.nextSecurity = gate.future;
      final refresh = find.byWidgetPredicate(
        (widget) =>
            widget is BloatIconButton &&
            widget.tooltip == 'Refresh security status',
      );
      await tester.ensureVisible(refresh);
      await tester.tap(refresh);
      await tester.pump();
      expect(
        tester.state<SettingsPanelState>(find.byType(SettingsPanel)).canDismiss,
        isFalse,
      );
      await windows.onCloseSettings!();
      await tester.pump();
      expect(find.byType(SettingsPanel), findsOneWidget);
      expect(windows.closeCalls, 0);
      gate.complete(account.security);
      await tester.pumpAndSettle();
      await windows.onCloseSettings!();
      await tester.pumpAndSettle();
      expect(find.byType(SettingsPanel), findsNothing);
      expect(windows.closeCalls, 1);
      expect(account.shutdowns, 0);
      expect(tester.takeException(), isNull);
    },
  );
}
