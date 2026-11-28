import 'dart:async';
import 'dart:ui' show AppExitResponse;

import 'package:bloat/app/bloat_app.dart';
import 'package:bloat/app/connected_account.dart';
import 'package:bloat/app/desktop_shell.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/account_backend.dart';
import 'package:bloat/core/account_lifecycle.dart';
import 'package:bloat/core/appearance.dart';
import 'package:bloat/core/chat_backend.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/workspace.dart';
import 'package:bloat/platform/app_preferences.dart';
import 'package:bloat/platform/quit_presentation.dart';
import 'package:flutter_test/flutter_test.dart';

import 'chat_controller_test.dart' show firstRoom, secondRoom;
import 'notification_coordinator_test.dart' show TestDesktop;
import 'support/multi_account_backend.dart';
import 'workspace_controller_test.dart' show WorkspaceTestBackend;
import 'support/generic_platform.dart';

class _Backend extends WorkspaceTestBackend {
  _Backend(this.userId, {String draft = ''})
    : super(
        WorkspaceSnapshot(
          selectedRoomId: firstRoom.id,
          drafts: draft.isEmpty ? const {} : {firstRoom.id: draft},
        ),
      );
  @override
  final String userId;
  @override
  Stream<TimelineBatch> watchTimeline(String roomId, int subscriptionId) =>
      Stream.value(
        TimelineBatch(
          subscriptionId: subscriptionId,
          sequence: 0,
          messages: const [],
        ),
      );
}

class _Preferences extends AppPreferencesStore {
  _Preferences(this.saved);
  AppPreferences saved;
  Future<AppPreferences?>? nextRead;
  int reads = 0, writes = 0;
  @override
  Future<AppPreferences?> read() async {
    reads++;
    final pending = nextRead;
    nextRead = null;
    return pending == null ? saved : await pending;
  }

  @override
  Future<void> write(AppPreferences value) async {
    writes++;
    saved = value;
  }
}

const _filteredSpace = ChatRoom(
  id: '!filtered-space:test',
  name: 'Filtered Space',
  isSpace: true,
  spaceChildren: ['!second:test'],
);

class _SpaceBackend extends _Backend {
  _SpaceBackend(super.userId);
  @override
  Stream<RoomListUpdate> watchRooms() => Stream.value(
    RoomListUpdate(
      rooms: [firstRoom, secondRoom, _filteredSpace],
      status: ConnectionStatus.online,
    ),
  );
}

DesktopShell _shell(WidgetTester tester) =>
    tester.widget<DesktopShell>(find.byType(DesktopShell));
void _prepare(WidgetTester tester) {
  tester.view.physicalSize = const Size(1180, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  addTearDown(() async {
    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
  });
}

class _QuitBackend extends _Backend implements CheckedShutdownBackend {
  _QuitBackend(super.userId);
  final commitGate = Completer<void>(), cleanupGate = Completer<void>();
  bool failCleanup = true;
  int commits = 0;
  @override
  Future<void> prepareShutdownChecked() async {}
  @override
  Future<void> commitShutdown() async {
    commits++;
    await commitGate.future;
  }

  @override
  Future<void> cancelShutdown() async {}
  @override
  Future<void> shutdown() async {
    await cleanupGate.future;
    if (failCleanup) {
      throw const ChatFailure('Synthetic account cleanup failure');
    }
    await super.shutdown();
  }
}

class _Presentation extends QuitPresentation {
  VoidCallback? reopen;
  bool userInitiated = false;
  @override
  void attach(VoidCallback onReopen) => reopen = onReopen;
  @override
  void dispose() {}
  @override
  Future<void> begin() async {}
  @override
  Future<bool> isUserInitiated() async => userInitiated;
  @override
  Future<void> finish() async {}
}

Future<void> _advance(WidgetTester tester) async {
  for (var i = 0; i < 12; i++) {
    await tester.pump(const Duration(milliseconds: 10));
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
  }
}

void main() {
  useGenericPlatform();
  for (final sameAccount in [false, true]) {
    genericTestWidgets(
      'automatic room restore preserves a saved Space filter (same account: $sameAccount)',
      (tester) async {
        _prepare(tester);
        final first = _SpaceBackend('@a:test'),
            second = _SpaceBackend('@b:test');
        final spaceOwner = sameAccount ? first : second;
        final filter = (
          accountId: spaceOwner.userId,
          spaceId: _filteredSpace.id,
        );
        await tester.pumpWidget(
          BloatApp(
            preferencesStore: _Preferences(
              AppPreferences(
                selectedAccountId: first.userId,
                selectedSpaceAccountId: spaceOwner.userId,
                selectedSpaceId: _filteredSpace.id,
              ),
            ),
            loadAccounts: () async => [
              for (final backend in [first, if (!sameAccount) second])
                AccountRestoreRequest(
                  id: backend.userId,
                  userId: backend.userId,
                  restore: () async => backend,
                ),
            ],
          ),
        );
        await tester.pumpAndSettle();
        final shell = _shell(tester), navigation = _shell(tester).navigation!;
        expect(shell.controller.backend, same(first));
        expect(shell.controller.selection.value?.id, firstRoom.id);
        expect(shell.controller.navigationIntent, 0);
        expect(navigation.selectedSpace, filter);
        expect(navigation.visibleRooms.single.ref, (
          accountId: spaceOwner.userId,
          roomId: secondRoom.id,
        ));

        // Explicitly opening the already selected room through the switcher
        // must still reveal it outside the restored sidebar filter.
        await navigation.openRoom((
          accountId: first.userId,
          roomId: firstRoom.id,
        ));
        await tester.pumpAndSettle();
        expect(navigation.selectedSpace, isNull);
      },
    );
  }

  genericTestWidgets(
    'a sign-out completed during restore makes the platform forget its account',
    (tester) async {
      _prepare(tester);
      final desktop = TestDesktop();
      final first = _Backend('@a:test');
      await tester.pumpWidget(
        BloatApp(
          desktopServices: desktop,
          loadAccounts: () async => [
            AccountRestoreRequest(
              id: 'signed-out',
              userId: '@b:test',
              // The pending sign-out finishes while the account restores.
              restore: () async => null,
            ),
            AccountRestoreRequest(
              id: first.userId,
              userId: first.userId,
              restore: () async => first,
            ),
          ],
        ),
      );
      await tester.pumpAndSettle();
      final published = [
        for (final call in desktop.calls)
          if (call.$1 == 'accounts') (call.$2!['ids'] as List).toSet(),
      ];
      // The remaining accounts are published without the signed-out one, so
      // its delivery records are pruned, and the other account keeps its own.
      expect(published, isNotEmpty);
      expect(published.last, {first.userId});
      await tester.pumpWidget(const SizedBox());
    },
  );

  genericTestWidgets(
    'Remove saved sign-in chooses local removal after a failed revocation',
    (tester) async {
      _prepare(tester);
      final first = _Backend('@a:test');
      final actions = <String>[];
      var preparationFails = true;
      await tester.pumpWidget(
        BloatApp(
          loadAccounts: () async => [
            AccountRestoreRequest(
              id: first.userId,
              userId: first.userId,
              restore: () async => first,
            ),
            AccountRestoreRequest(
              id: 'inactive',
              userId: '@b:test',
              restore: () async => throw LogoutCleanupFailure(
                retryCleanup: () async => actions.add('retry server'),
                prepareLocalRemoval: () async {
                  actions.add('prepare');
                  if (preparationFails) {
                    throw const ChatFailure('Unlock secure storage');
                  }
                },
              ),
              removeSavedSignIn: () async => actions.add('remove locally'),
            ),
          ],
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey(('account-menu', 'inactive'))),
      );
      await tester.pump();
      await tester.tap(find.text('Remove saved sign-in'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Remove saved sign-in'));
      await tester.pumpAndSettle();
      expect(actions, ['prepare']);
      expect(_shell(tester).navigation!.account('inactive'), isNotNull);
      preparationFails = false;
      await tester.tap(
        find.byKey(const ValueKey(('account-menu', 'inactive'))),
      );
      await tester.pump();
      await tester.tap(find.text('Remove saved sign-in'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Remove saved sign-in'));
      await tester.pumpAndSettle();
      expect(actions, ['prepare', 'prepare', 'remove locally']);
      expect(_shell(tester).navigation!.account('inactive'), isNull);
      await tester.pumpWidget(const SizedBox());
    },
  );
  for (final failRemoval in [false, true]) {
    genericTestWidgets(
      'saved sign-in removal blocks concurrent restore and releases failed removal (failure: $failRemoval)',
      (tester) async {
        _prepare(tester);
        final first = _Backend('@a:test'), unavailable = _Backend('@b:test');
        final removal = Completer<void>();
        var attempts = 0;
        addTearDown(() {
          if (!removal.isCompleted) removal.complete();
        });
        await tester.pumpWidget(
          BloatApp(
            loadAccounts: () async => [
              AccountRestoreRequest(
                id: first.userId,
                userId: first.userId,
                restore: () async => first,
              ),
              AccountRestoreRequest(
                id: unavailable.userId,
                userId: unavailable.userId,
                restore: () async {
                  if (++attempts == 1) {
                    throw const ChatFailure('Session expired');
                  }
                  return unavailable;
                },
                removeSavedSignIn: () async {
                  await removal.future;
                  if (failRemoval) {
                    throw const ChatFailure('Secure storage unavailable');
                  }
                },
              ),
            ],
          ),
        );
        await tester.pumpAndSettle();
        final owner = _shell(tester).controller;
        await tester.tap(
          find.byKey(ValueKey(('account-menu', unavailable.userId))),
        );
        await tester.pump();
        await tester.tap(find.text('Remove saved sign-in'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Remove saved sign-in'));
        await tester.pump();

        // A retry callback already queued by the old view must be rejected by
        // the owner even after its removal controls have become busy.
        _shell(tester).onRetryAccount!(unavailable.userId);
        await tester.pump();
        expect(attempts, 1);
        expect(_shell(tester).controller, same(owner));
        expect(find.text('Removing saved sign-in…'), findsOneWidget);
        expect(find.text('Retry'), findsNothing);
        removal.complete();
        await tester.pumpAndSettle();

        if (failRemoval) {
          expect(find.text('Secure storage unavailable'), findsOneWidget);
          expect(find.text('Retry'), findsOneWidget);
          await tester.tap(find.text('Retry'));
          await tester.pumpAndSettle();
          expect(attempts, 2);
          expect(
            _shell(tester).navigation!
                .account(unavailable.userId)
                ?.controller
                ?.backend,
            same(unavailable),
          );
        } else {
          expect(
            _shell(tester).navigation!.account(unavailable.userId),
            isNull,
          );
          _shell(tester).onRetryAccount!(unavailable.userId);
          await tester.pumpAndSettle();
          expect(attempts, 1);
        }
      },
    );
  }

  genericTestWidgets(
    'late preferred restore cannot override room navigation in first ready account',
    (tester) async {
      _prepare(tester);
      final first = _Backend('@a:test'), later = _Backend('@b:test');
      final gate = Completer<ChatBackend?>();
      final preferences = _Preferences(
        AppPreferences(selectedAccountId: later.userId),
      );
      await tester.pumpWidget(
        BloatApp(
          preferencesStore: preferences,
          loadAccounts: () async => [
            AccountRestoreRequest(
              id: first.userId,
              userId: first.userId,
              restore: () async => first,
            ),
            AccountRestoreRequest(
              id: later.userId,
              userId: later.userId,
              restore: () => gate.future,
            ),
          ],
        ),
      );
      await tester.pumpAndSettle();
      expect(_shell(tester).controller.backend, same(first));
      await tester.tap(
        find.byKey(ValueKey((accountId: first.userId, roomId: secondRoom.id))),
      );
      await tester.pumpAndSettle();
      expect(_shell(tester).controller.selection.value?.id, secondRoom.id);
      gate.complete(later);
      await tester.pumpAndSettle();
      expect(
        _shell(tester).controller.backend,
        same(first),
        reason: 'User deliberately opened a room in this account while restoration was still pending',
      );
      await tester.pump(const Duration(milliseconds: 250));
      expect(preferences.saved.selectedAccountId, first.userId);
    },
  );

  genericTestWidgets(
    'background Space creation dialog obscures active conversation',
    (tester) async {
      _prepare(tester);
      final first = MultiAccountBackend('@a:test'),
          second = MultiAccountBackend('@b:test'),
          third = MultiAccountBackend('@c:test');
      await tester.pumpWidget(
        BloatApp(initialBackends: [first, second, third]),
      );
      await tester.pumpAndSettle();
      final owner = _shell(tester).controller;
      await _shell(tester).navigation!
          .openRoom((accountId: first.userId, roomId: sharedRoom.id));
      _shell(tester).navigation!
          .selectSpace((accountId: second.userId, spaceId: sharedSpace.id));
      await tester.pumpAndSettle();
      expect(owner.conversationObscured.value, isFalse);
      await tester.tap(find.byKey(const ValueKey('new-conversation')));
      await tester.pump();
      await tester.tap(find.text('New direct message…'));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('room-target')), findsOneWidget);
      expect(
        owner.conversationObscured.value,
        isTrue,
        reason: 'Dialog covers the active account even though its operation targets another account',
      );
      final navigation = _shell(tester).navigation!;
      navigation.selectAccount(third.userId, userInitiated: false);
      await tester.pumpAndSettle();
      expect(_shell(tester).controller.backend, same(third));
      expect(
        _shell(tester).controller.conversationObscured.value,
        isTrue,
        reason: 'A late account activation must remain covered by the existing dialog',
      );
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(_shell(tester).controller.conversationObscured.value, isFalse);
      expect(
        owner.conversationObscured.value,
        isTrue,
        reason: 'The original account remains hidden after the dialog closes',
      );
    },
  );
  genericTestWidgets('restored Space survives first online room publication', (
    tester,
  ) async {
    _prepare(tester);
    final first = MultiAccountBackend('@a:test');
    await tester.pumpWidget(
      BloatApp(
        preferencesStore: _Preferences(
          AppPreferences(
            selectedAccountId: first.userId,
            selectedSpaceAccountId: first.userId,
            selectedSpaceId: sharedSpace.id,
          ),
        ),
        loadAccounts: () async => [
          AccountRestoreRequest(
            id: first.userId,
            userId: first.userId,
            restore: () async => first,
          ),
        ],
      ),
    );
    await tester.pumpAndSettle();
    expect(
      _shell(tester).controller.rooms.value
          .where((r) => r.id == sharedSpace.id),
      isNotEmpty,
    );
    expect(_shell(tester).navigation!.selectedSpace, (
      accountId: first.userId,
      spaceId: sharedSpace.id,
    ));
    first.publish(rooms: [sharedRoom]);
    await tester.pumpAndSettle();
    expect(
      _shell(tester).navigation!.selectedSpace,
      isNull,
      reason: 'An online room snapshot still clears a Space that was removed',
    );
  });

  genericTestWidgets(
    'cleanup retry attaches a late backend retained during committed reopen',
    (tester) async {
      _prepare(tester);
      final first = _QuitBackend('@a:test'),
          replacement = _Backend('@a:test'),
          later = _Backend('@b:test');
      final gate = Completer<ChatBackend?>();
      final presentation = _Presentation();
      var restores = 0;
      await tester.pumpWidget(
        BloatApp(
          quitPresentation: presentation,
          loadAccounts: () async => [
            AccountRestoreRequest(
              id: first.userId,
              userId: first.userId,
              restore: () async => restores++ == 0 ? first : replacement,
            ),
            AccountRestoreRequest(
              id: later.userId,
              userId: later.userId,
              restore: () => gate.future,
            ),
          ],
        ),
      );
      await tester.pumpAndSettle();
      final exiting = tester.binding.handleRequestAppExit();
      await tester.pump();
      expect(first.commits, 1);
      presentation.reopen!();
      gate.complete(later);
      await tester.pump();
      first.commitGate.complete();
      await _advance(tester);
      await exiting;
      first.cleanupGate.complete();
      await _advance(tester);
      expect(find.text('Synthetic account cleanup failure'), findsOneWidget);
      first.failCleanup = false;
      await tester.tap(find.text('Retry'));
      await _advance(tester);
      expect(_shell(tester).controller.backend, same(replacement));
      expect(
        _shell(tester).navigation!.account(later.userId)!.controller?.backend,
        same(later),
      );
    },
  );

  genericTestWidgets(
    'preferred restore selects the saved account before user navigation',
    (tester) async {
      _prepare(tester);
      final first = _Backend('@a:test', draft: 'Restored draft'),
          later = _Backend('@b:test');
      final gate = Completer<ChatBackend?>();
      final preferences = _Preferences(
        AppPreferences(selectedAccountId: later.userId),
      );
      addTearDown(() {
        if (!gate.isCompleted) gate.complete(null);
      });
      await tester.pumpWidget(
        BloatApp(
          preferencesStore: preferences,
          loadAccounts: () async => [
            AccountRestoreRequest(
              id: first.userId,
              userId: first.userId,
              restore: () async => first,
            ),
            AccountRestoreRequest(
              id: later.userId,
              userId: later.userId,
              restore: () => gate.future,
            ),
          ],
        ),
      );
      await tester.pumpAndSettle();
      expect(_shell(tester).controller.backend, same(first));
      expect(_shell(tester).controller.composerEditRevision, 0);
      expect(
        tester
            .widget<BloatTextField>(find.byKey(const ValueKey('message-input')))
            .controller!
            .text,
        'Restored draft',
      );
      await tester.pump(const Duration(milliseconds: 250));
      expect(gate.isCompleted, isFalse);
      expect(preferences.saved.selectedAccountId, later.userId);
      final shell = _shell(tester);
      shell.onAppearanceChanged!(
        shell.appearance.copyWith(palette: BloatPalette.orange),
      );
      shell.onLayoutChanged!(sidebarWidth: 320, usernameWidth: 185);
      shell.navigation!.setGrouped(false);
      await tester.pump(const Duration(milliseconds: 250));
      expect(preferences.saved.appearance.palette, BloatPalette.orange);
      expect(preferences.saved.sidebarWidth, 320);
      expect(preferences.saved.usernameWidth, 185);
      expect(preferences.saved.grouped, isFalse);
      expect(preferences.saved.selectedAccountId, later.userId);
      gate.complete(later);
      await tester.pumpAndSettle();
      expect(_shell(tester).controller.backend, same(later));
      await tester.pump(const Duration(milliseconds: 250));
      expect(preferences.saved.selectedAccountId, later.userId);
    },
  );

  for (final intent in ['none', 'account', 'room', 'composer']) {
    genericTestWidgets(
      'quit saves $intent account intent without waiting for a preferred restore',
      (tester) async {
        _prepare(tester);
        final first = _Backend('@a:test'), later = _Backend('@b:test');
        final gate = Completer<ChatBackend?>();
        addTearDown(() {
          if (!gate.isCompleted) gate.complete(null);
        });
        final preferences = _Preferences(
          AppPreferences(selectedAccountId: later.userId),
        );
        await tester.pumpWidget(
          BloatApp(
            preferencesStore: preferences,
            quitPresentation: _Presentation()..userInitiated = true,
            loadAccounts: () async => [
              AccountRestoreRequest(
                id: first.userId,
                userId: first.userId,
                restore: () async => first,
              ),
              AccountRestoreRequest(
                id: later.userId,
                userId: later.userId,
                restore: () => gate.future,
              ),
            ],
          ),
        );
        await tester.pumpAndSettle();
        await tester.pump(const Duration(milliseconds: 250));
        expect(_shell(tester).controller.backend, same(first));
        expect(preferences.saved.selectedAccountId, later.userId);
        switch (intent) {
          case 'account':
            _shell(tester).navigation!.selectAccount(first.userId);
          case 'room':
            await _shell(tester).navigation!
                .openRoom((accountId: first.userId, roomId: secondRoom.id));
          case 'composer':
            await tester.enterText(
              find.byKey(const ValueKey('message-input')),
              'Stay in A',
            );
        }
        await tester.runAsync(() async {
          expect(
            await tester.binding.handleRequestAppExit().timeout(
              const Duration(milliseconds: 300),
            ),
            AppExitResponse.exit,
          );
        });
        expect(gate.isCompleted, isFalse);
        expect(
          preferences.saved.selectedAccountId,
          intent == 'none' ? later.userId : first.userId,
        );
      },
    );
  }

  for (final outcome in ['missing', 'null', 'failure']) {
    genericTestWidgets(
      'a $outcome preferred account saves the ready fallback',
      (tester) async {
        _prepare(tester);
        final first = _Backend('@a:test');
        const preferred = '@b:test';
        final gate = Completer<ChatBackend?>();
        addTearDown(() {
          if (!gate.isCompleted) gate.complete(null);
        });
        final preferences = _Preferences(
          const AppPreferences(selectedAccountId: preferred),
        );
        await tester.pumpWidget(
          BloatApp(
            preferencesStore: preferences,
            loadAccounts: () async => [
              AccountRestoreRequest(
                id: first.userId,
                userId: first.userId,
                restore: () async => first,
              ),
              if (outcome != 'missing')
                AccountRestoreRequest(
                  id: preferred,
                  userId: preferred,
                  restore: () => gate.future,
                ),
            ],
          ),
        );
        await tester.pumpAndSettle();
        expect(_shell(tester).controller.backend, same(first));
        if (outcome == 'failure') {
          gate.completeError(const ChatFailure('Synthetic restore failure'));
        } else {
          gate.complete(null);
        }
        await tester.pumpAndSettle();
        await tester.pump(const Duration(milliseconds: 250));
        expect(_shell(tester).controller.backend, same(first));
        expect(preferences.saved.selectedAccountId, first.userId);
      },
    );
  }

  genericTestWidgets(
    'quit does not save a catalog choice while all restores are held',
    (tester) async {
      _prepare(tester);
      final gate = Completer<ChatBackend?>();
      addTearDown(() {
        if (!gate.isCompleted) gate.complete(null);
      });
      final preferences = _Preferences(
        const AppPreferences(selectedAccountId: '@b:test'),
      );
      await tester.pumpWidget(
        BloatApp(
          preferencesStore: preferences,
          quitPresentation: _Presentation()..userInitiated = true,
          loadAccounts: () async => [
            for (final id in ['@a:test', '@b:test'])
              AccountRestoreRequest(
                id: id,
                userId: id,
                restore: () => gate.future,
              ),
          ],
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(DesktopShell), findsNothing);
      expect(preferences.writes, 0);
      await tester.runAsync(() async {
        expect(
          await tester.binding.handleRequestAppExit().timeout(
            const Duration(milliseconds: 300),
          ),
          AppExitResponse.exit,
        );
      });
      expect(gate.isCompleted, isFalse);
      expect(preferences.saved.selectedAccountId, '@b:test');
      expect(preferences.writes, 0);
    },
  );

  genericTestWidgets(
    'failed restores do not save a catalog choice before any chat is ready',
    (tester) async {
      _prepare(tester);
      final first = Completer<ChatBackend?>();
      addTearDown(() {
        if (!first.isCompleted) first.complete(null);
      });
      final preferences = _Preferences(
        const AppPreferences(selectedAccountId: '@b:test'),
      );
      await tester.pumpWidget(
        BloatApp(
          preferencesStore: preferences,
          quitPresentation: _Presentation()..userInitiated = true,
          loadAccounts: () async => [
            AccountRestoreRequest(
              id: '@a:test',
              userId: '@a:test',
              restore: () => first.future,
            ),
            AccountRestoreRequest(
              id: '@b:test',
              userId: '@b:test',
              restore: () async => throw const ChatFailure('Preferred failed'),
            ),
          ],
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(DesktopShell), findsNothing);
      expect(preferences.saved.selectedAccountId, '@b:test');
      expect(preferences.writes, 0);
      first.completeError(const ChatFailure('Fallback failed'));
      await tester.pumpAndSettle();
      await tester.pump(const Duration(milliseconds: 250));
      expect(preferences.writes, 0);
      await tester.runAsync(() async {
        expect(
          await tester.binding.handleRequestAppExit().timeout(
            const Duration(milliseconds: 300),
          ),
          AppExitResponse.exit,
        );
      });
      expect(preferences.saved.selectedAccountId, '@b:test');
      expect(preferences.writes, 0);
    },
  );

  for (final readFails in [false, true]) {
    genericTestWidgets(
      'quit cannot overwrite preferences after a ${readFails ? 'failed' : 'held'} reopen read',
      (tester) async {
        _prepare(tester);
        final backend = _QuitBackend('@a:test')..failCleanup = false;
        backend.cleanupGate.complete();
        final preferences = _Preferences(const AppPreferences());
        final presentation = _Presentation();
        final read = Completer<AppPreferences?>();
        addTearDown(() {
          if (!read.isCompleted) read.complete(null);
        });
        await tester.pumpWidget(
          BloatApp(
            initialBackend: backend,
            preferencesStore: preferences,
            quitPresentation: presentation,
            loadAccounts: () async => [],
          ),
        );
        await tester.pumpAndSettle();
        preferences.nextRead = read.future;
        final exiting = tester.binding.handleRequestAppExit();
        await tester.pump();
        presentation.reopen!();
        backend.commitGate.complete();
        await _advance(tester);
        expect(await exiting, AppExitResponse.cancel);
        expect(preferences.reads, 1);
        if (readFails) {
          read.completeError(
            const ChatFailure('Synthetic saved preferences unavailable'),
          );
          await _advance(tester);
          expect(
            find.text('Synthetic saved preferences unavailable'),
            findsOneWidget,
          );
        }
        final before = preferences.saved.toJson(), writes = preferences.writes;
        presentation.userInitiated = true;
        await tester.runAsync(() async {
          expect(
            await tester.binding.handleRequestAppExit().timeout(
              const Duration(milliseconds: 300),
            ),
            AppExitResponse.exit,
          );
        });
        expect(preferences.saved.toJson(), before);
        expect(preferences.writes, writes);
      },
    );
  }

  genericTestWidgets(
    'a null preference read on reopen clears the previous preferred account',
    (tester) async {
      _prepare(tester);
      final first = _Backend('@a:test');
      final selected = _QuitBackend('@b:test')..failCleanup = false;
      selected.cleanupGate.complete();
      final restoredFirst = _Backend(first.userId);
      final restoredSelected = _Backend(selected.userId);
      final gate = Completer<ChatBackend?>();
      addTearDown(() {
        if (!gate.isCompleted) gate.complete(null);
      });
      final preferences = _Preferences(
        AppPreferences(selectedAccountId: selected.userId),
      );
      final presentation = _Presentation();
      var loads = 0;
      await tester.pumpWidget(
        BloatApp(
          preferencesStore: preferences,
          quitPresentation: presentation,
          loadAccounts: () async {
            final initial = loads++ == 0;
            return [
              AccountRestoreRequest(
                id: first.userId,
                userId: first.userId,
                restore: () async => initial ? first : restoredFirst,
              ),
              AccountRestoreRequest(
                id: selected.userId,
                userId: selected.userId,
                restore: () async => initial ? selected : await gate.future,
              ),
            ];
          },
        ),
      );
      await tester.pumpAndSettle();
      expect(_shell(tester).controller.backend, same(selected));
      preferences.nextRead = Future.value(null);
      final exiting = tester.binding.handleRequestAppExit();
      await tester.pump();
      presentation.reopen!();
      selected.commitGate.complete();
      await _advance(tester);
      expect(await exiting, AppExitResponse.cancel);
      expect(loads, 2);
      gate.complete(restoredSelected);
      await _advance(tester);
      await tester.pumpAndSettle();
      await tester.pump(const Duration(milliseconds: 250));
      expect(_shell(tester).controller.backend, same(restoredFirst));
      expect(preferences.saved.selectedAccountId, first.userId);
    },
  );

  genericTestWidgets(
    'committed reopen restores the selected account despite earlier navigation',
    (tester) async {
      _prepare(tester);
      final first = _Backend('@a:test');
      final selected = _QuitBackend('@b:test')..failCleanup = false;
      selected.cleanupGate.complete();
      final restoredFirst = _Backend(first.userId);
      final restoredSelected = _Backend(selected.userId);
      final gate = Completer<ChatBackend?>();
      final preferences = _Preferences(const AppPreferences());
      final presentation = _Presentation();
      var selectedRestoreStarted = false;
      await tester.pumpWidget(
        BloatApp(
          initialBackends: [first, selected],
          preferencesStore: preferences,
          quitPresentation: presentation,
          loadAccounts: () async => [
            AccountRestoreRequest(
              id: first.userId,
              userId: first.userId,
              restore: () async => restoredFirst,
            ),
            AccountRestoreRequest(
              id: selected.userId,
              userId: selected.userId,
              restore: () {
                selectedRestoreStarted = true;
                return gate.future;
              },
            ),
          ],
        ),
      );
      await tester.pumpAndSettle();
      _shell(tester).navigation!.selectAccount(selected.userId);
      await tester.pumpAndSettle();
      final exiting = tester.binding.handleRequestAppExit();
      await tester.pump();
      expect(selected.commits, 1);
      expect(preferences.saved.selectedAccountId, selected.userId);
      presentation.reopen!();
      selected.commitGate.complete();
      await _advance(tester);
      await exiting;
      expect(selectedRestoreStarted, isTrue);
      gate.complete(restoredSelected);
      await _advance(tester);
      expect(
        _shell(tester).controller.backend,
        same(restoredSelected),
        reason: 'Navigation in the closed UI must not block its saved account from being restored',
      );
    },
  );

  genericTestWidgets(
    'late preferred restore cannot replace an account while its composer is edited',
    (tester) async {
      _prepare(tester);
      final first = _Backend('@a:test'), later = _Backend('@b:test');
      final gate = Completer<ChatBackend?>();
      final preferences = _Preferences(
        AppPreferences(selectedAccountId: later.userId),
      );
      await tester.pumpWidget(
        BloatApp(
          preferencesStore: preferences,
          loadAccounts: () async => [
            AccountRestoreRequest(
              id: first.userId,
              userId: first.userId,
              restore: () async => first,
            ),
            AccountRestoreRequest(
              id: later.userId,
              userId: later.userId,
              restore: () => gate.future,
            ),
          ],
        ),
      );
      await tester.pumpAndSettle();
      final owner = _shell(tester).controller;
      expect(owner.selection.value?.id, firstRoom.id);
      expect(owner.navigationIntent, 0);
      final input = find.byKey(const ValueKey('message-input'));
      await tester.enterText(input, 'Keep typing in A');
      expect(owner.draftFor(firstRoom.id), 'Keep typing in A');
      expect(owner.navigationIntent, 0);
      gate.complete(later);
      await tester.pumpAndSettle();
      expect(
        _shell(tester).controller,
        same(owner),
        reason:
            'A late restore must not replace the composer the user is editing',
      );
      expect(
        tester.widget<BloatTextField>(input).controller!.text,
        'Keep typing in A',
      );
      await tester.pump(const Duration(milliseconds: 250));
      expect(preferences.saved.selectedAccountId, first.userId);
    },
  );
}
