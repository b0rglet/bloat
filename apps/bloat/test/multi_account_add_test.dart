import 'dart:async';

import 'package:bloat/app/bloat_app.dart';
import 'package:bloat/app/connected_account.dart';
import 'package:bloat/app/desktop_shell.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/appearance.dart';
import 'package:bloat/core/chat_backend.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/workspace.dart';
import 'package:bloat/features/timeline/username_column_handle.dart';
import 'package:bloat/platform/app_preferences.dart';
import 'package:bloat/platform/desktop_shortcuts.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'chat_controller_test.dart' show firstRoom;
import 'support/glass_finders.dart';
import 'workspace_controller_test.dart' show WorkspaceTestBackend;
import 'support/generic_platform.dart';

class _Backend extends WorkspaceTestBackend {
  _Backend(this.userId, {BloatPalette palette = BloatPalette.dark})
    : super(
        WorkspaceSnapshot(
          selectedRoomId: firstRoom.id,
          drafts: {firstRoom.id: 'Draft for $userId'},
          appearance: AppearancePreferences(palette: palette),
        ),
      );
  @override
  final String userId;
  int starts = 0, closes = 0;
  final sent = <(String, String)>[];

  @override
  Future<void> sendText(String roomId, String body) async {
    sent.add((roomId, body));
  }

  @override
  Stream<RoomListUpdate> watchRooms() {
    starts++;
    return super.watchRooms();
  }

  @override
  Stream<TimelineBatch> watchTimeline(String roomId, int subscriptionId) {
    openedRooms.add(roomId);
    return Stream.value(
      TimelineBatch(
        subscriptionId: subscriptionId,
        sequence: 0,
        messages: [
          ChatMessage(
            id: 'event',
            senderId: '@peer:test',
            senderName: 'Peer',
            body: 'Message for $userId',
            timestamp: DateTime(2026),
          ),
        ],
      ),
    );
  }

  @override
  Future<void> shutdown() async {
    closes++;
    await super.shutdown();
  }
}

class _Preferences extends AppPreferencesStore {
  AppPreferences? saved;
  @override
  Future<AppPreferences?> read() async => saved;
  @override
  Future<void> write(AppPreferences value) async => saved = value;
}

DesktopShell _shell(WidgetTester tester) =>
    tester.widget<DesktopShell>(find.byType(DesktopShell));

Future<void> _openAdd(WidgetTester tester) async {
  await tester.tap(find.byKey(const ValueKey('add-account')));
  await tester.pumpAndSettle();
  expect(find.text('Add an account'), findsOneWidget);
}

Future<void> _submit(WidgetTester tester) async {
  await tester.enterText(find.byType(BloatTextFormField).at(1), '@new:test');
  await tester.enterText(find.byType(BloatTextFormField).at(2), 'fixture-only');
  await tester.ensureVisible(find.text('Sign in'));
  await tester.tap(find.text('Sign in'));
  await tester.pump();
}

void main() {
  useGenericPlatform();
  void prepare(WidgetTester tester) {
    tester.view.physicalSize = const Size(1180, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    });
  }

  genericTestWidgets(
    'adding an account preserves the live owner and draft during sign-in',
    (tester) async {
      prepare(tester);
      final first = _Backend('@alice:test'), second = _Backend('@bob:test');
      final gate = Completer<ChatBackend>();
      await tester.pumpWidget(
        BloatApp(
          initialBackends: [first],
          signIn: ({
            required homeserver,
            required username,
            required password,
          }) => gate.future,
        ),
      );
      await tester.pumpAndSettle();
      final owner = _shell(tester).controller;
      await tester.enterText(
        find.byKey(const ValueKey('message-input')),
        'Keep Alice draft',
      );
      await _openAdd(tester);
      await _submit(tester);
      expect(first.closes, 0);
      expect(first.starts, 1);
      expect(owner.draftFor(firstRoom.id), 'Keep Alice draft');
      gate.complete(second);
      await tester.pumpAndSettle();
      final navigation = _shell(tester).navigation!;
      expect(navigation.accounts, hasLength(2));
      expect(_shell(tester).controller.backend, same(second));
      navigation.selectAccount(first.userId);
      await tester.pumpAndSettle();
      expect(_shell(tester).controller, same(owner));
      expect(
        tester
            .widget<BloatTextField>(find.byKey(const ValueKey('message-input')))
            .controller!
            .text,
        'Keep Alice draft',
      );
      expect(first.openedRooms, [firstRoom.id]);
      expect(first.closes, 0);
      expect(second.starts, 1);
    },
  );

  genericTestWidgets(
    'back from add account leaves the existing conversation usable',
    (tester) async {
      prepare(tester);
      final backend = _Backend('@alice:test');
      var attempts = 0;
      await tester.pumpWidget(
        BloatApp(
          initialBackends: [backend],
          signIn:
              ({
                required homeserver,
                required username,
                required password,
              }) async {
                attempts++;
                throw StateError('Sign-in should not run');
              },
        ),
      );
      await tester.pumpAndSettle();
      final owner = _shell(tester).controller;
      await _openAdd(tester);
      await tester.tap(findGlassTooltip('Back to conversations'));
      await tester.pumpAndSettle();
      expect(_shell(tester).controller, same(owner));
      expect(owner.conversationObscured.value, isFalse);
      await tester.enterText(
        find.byKey(const ValueKey('message-input')),
        'Still typing',
      );
      expect(owner.draftFor(firstRoom.id), 'Still typing');
      expect(attempts, 0);
      expect(backend.closes, 0);
    },
  );

  for (final sameInstance in [true, false]) {
    genericTestWidgets(
      'duplicate account cannot replace the current owner (same instance: $sameInstance)',
      (tester) async {
        prepare(tester);
        final first = _Backend('@alice:test');
        final duplicate = sameInstance ? first : _Backend(first.userId);
        await tester.pumpWidget(
          BloatApp(
            initialBackends: [first],
            signIn: ({
              required homeserver,
              required username,
              required password,
            }) async => duplicate,
          ),
        );
        await tester.pumpAndSettle();
        final owner = _shell(tester).controller;
        await _openAdd(tester);
        await _submit(tester);
        await tester.pumpAndSettle();
        expect(_shell(tester).controller, same(owner));
        expect(_shell(tester).navigation!.accounts, hasLength(1));
        expect(owner.draftFor(firstRoom.id), 'Draft for ${first.userId}');
        expect(first.starts, 1);
        expect(first.closes, 0);
        if (!sameInstance) {
          expect(duplicate.starts, 0);
          expect(duplicate.closes, 1);
        }
      },
    );
  }

  genericTestWidgets(
    'root removes only the failed saved account after confirmation',
    (tester) async {
      prepare(tester);
      final first = _Backend('@alice:test');
      var removals = 0;
      var failRemoval = true;
      await tester.pumpWidget(
        BloatApp(
          loadAccounts: () async => [
            AccountRestoreRequest(
              id: first.userId,
              userId: first.userId,
              restore: () async => first,
            ),
            AccountRestoreRequest(
              id: '@expired:test',
              userId: '@expired:test',
              restore: () async => throw const ChatFailure('Session expired'),
              removeSavedSignIn: () async {
                removals++;
                if (failRemoval) {
                  throw const ChatFailure('Credential storage unavailable');
                }
              },
            ),
          ],
        ),
      );
      await tester.pumpAndSettle();
      final owner = _shell(tester).controller;
      Future<void> remove() async {
        await tester.tap(
          find.byKey(const ValueKey(('account-menu', '@expired:test'))),
        );
        await tester.pump();
        await tester.tap(find.text('Remove saved sign-in'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Remove saved sign-in'));
        await tester.pumpAndSettle();
      }

      await remove();
      expect(find.text('Credential storage unavailable'), findsOneWidget);
      expect(_shell(tester).navigation!.accounts, hasLength(2));
      failRemoval = false;
      await remove();
      expect(removals, 2);
      expect(
        _shell(tester).navigation!.accounts.single.controller,
        same(owner),
      );
      expect(owner.draftFor(firstRoom.id), 'Draft for ${first.userId}');
      expect(first.closes, 0);
      await tester.enterText(
        find.byKey(const ValueKey('message-input')),
        'Typing after removal',
      );
      expect(owner.draftFor(firstRoom.id), 'Typing after removal');
    },
  );

  genericTestWidgets(
    'shared send shortcut applies after switching accounts',
    (tester) async {
      prepare(tester);
      final first = _Backend('@alice:test'), second = _Backend('@bob:test');
      await tester.pumpWidget(BloatApp(initialBackends: [first, second]));
      await tester.pumpAndSettle();
      await tester.tap(findGlassTooltip('Appearance'));
      await tester.pumpAndSettle();
      final shortcut = find.text(desktopShortcutLabel('Enter'));
      await tester.ensureVisible(shortcut);
      await tester.tap(shortcut);
      await tester.tap(find.text('Done'));
      await tester.pumpAndSettle();

      _shell(tester).navigation!.selectAccount(second.userId);
      await tester.pumpAndSettle();
      expect(_shell(tester).appearance.sendKey, SendKey.modifiedEnter);
      final input = find.byKey(const ValueKey('message-input'));
      await tester.enterText(input, 'Message from Bob');
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(second.sent, isEmpty);
      expect(first.sent, isEmpty);
      expect(
        tester.widget<BloatTextField>(input).controller!.text,
        'Message from Bob',
      );
      expect(
        findGlassTooltip('Send message (${desktopShortcutLabel('Enter')})'),
        findsOneWidget,
      );

      final primary = usesCommandKey
          ? LogicalKeyboardKey.metaLeft
          : LogicalKeyboardKey.controlLeft;
      await tester.sendKeyDownEvent(primary);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.sendKeyUpEvent(primary);
      await tester.pumpAndSettle();
      expect(second.sent, [(firstRoom.id, 'Message from Bob')]);
      expect(first.sent, isEmpty);
      expect(tester.widget<BloatTextField>(input).controller!.text, isEmpty);
    },
    variant: TargetPlatformVariant({
      TargetPlatform.macOS,
      TargetPlatform.windows,
    }),
  );

  genericTestWidgets(
    'appearance and resized columns remain shared across account switches',
    (tester) async {
      prepare(tester);
      final first = _Backend('@alice:test');
      final second = _Backend('@bob:test', palette: BloatPalette.green);
      final preferences = _Preferences();
      await tester.pumpWidget(
        BloatApp(
          initialBackends: [first, second],
          preferencesStore: preferences,
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(findGlassTooltip('Appearance'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Orange'));
      await tester.tap(find.text('Done'));
      await tester.pumpAndSettle();
      final sidebar = find.byKey(const ValueKey('sidebar-resize'));
      await tester.drag(sidebar, const Offset(35, 0));
      await tester.pumpAndSettle();
      final username = find.byKey(const ValueKey('username-column-resize'));
      await tester.drag(username, const Offset(25, 0));
      await tester.pumpAndSettle();
      final sidebarPosition = tester.getCenter(sidebar).dx;
      final usernameWidth = tester.widget<UsernameColumnHandle>(username).width;
      expect(sidebarPosition, greaterThan(338));
      expect(usernameWidth, greaterThan(144));
      for (final backend in [second, first]) {
        _shell(tester).navigation!.selectAccount(backend.userId);
        await tester.pumpAndSettle();
        expect(_shell(tester).controller.backend, same(backend));
        expect(_shell(tester).appearance.palette, BloatPalette.orange);
        expect(tester.getCenter(sidebar).dx, sidebarPosition);
        expect(
          tester.widget<UsernameColumnHandle>(username).width,
          usernameWidth,
        );
      }
      await tester.pump(const Duration(milliseconds: 250));
      expect(preferences.saved!.appearance.palette, BloatPalette.orange);
      expect(preferences.saved!.usernameWidth, usernameWidth);
      expect(preferences.saved!.sidebarWidth, greaterThan(280));
      expect(first.closes, 0);
      expect(second.closes, 0);
    },
  );
}
