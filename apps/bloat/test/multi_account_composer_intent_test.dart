import 'dart:async';

import 'package:bloat/app/bloat_app.dart';
import 'package:bloat/app/connected_account.dart';
import 'package:bloat/app/desktop_shell.dart';
import 'package:bloat/app/glass_widgets.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/account_navigation.dart';
import 'package:bloat/core/chat_backend.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/composition_draft.dart';
import 'package:bloat/core/media_backend.dart';
import 'package:bloat/core/message_actions_backend.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/workspace.dart';
import 'package:bloat/platform/app_preferences.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'chat_controller_test.dart' show firstRoom;
import 'message_actions_controller_test.dart' show actionMessage;
import 'notification_coordinator_test.dart' show TestDesktop;
import 'polls_test.dart' show PollTestBackend;
import 'support/glass_finders.dart';
import 'support/generic_platform.dart';

class _Backend extends PollTestBackend
    implements WorkspaceBackend, MediaBackend {
  _Backend(this.userId, {bool savedReply = false, bool savedDraft = false})
    : initialWorkspace = WorkspaceSnapshot(
        selectedRoomId: firstRoom.id,
        drafts: {if (savedDraft) firstRoom.id: 'Restored draft'},
        compositions: {
          if (savedReply)
            firstRoom.id: CompositionDraft.capture(
              MessageComposition(
                CompositionKind.reply,
                actionMessage('target'),
              ),
              '',
            ),
        },
      );

  @override
  final String userId;
  @override
  final WorkspaceSnapshot initialWorkspace;
  final attachments = <(String, String, String, List<int>)>[];
  int logouts = 0;
  @override
  bool get isPreview => false;
  @override
  Future<void> saveWorkspace(WorkspaceSnapshot value) async {}
  @override
  Future<void> sendAttachment(
    String roomId,
    String name,
    String mime,
    Uint8List bytes, {
    String? caption,
  }) async {
    attachments.add((roomId, name, mime, bytes.toList()));
  }

  @override
  Future<void> logout() async {
    logouts++;
    await super.logout();
  }

  @override
  Future<Uint8List> downloadAttachment(String roomId, String id) async =>
      Uint8List(1);
  @override
  Stream<TimelineBatch> watchTimeline(String roomId, int subscriptionId) =>
      Stream.value(
        TimelineBatch(
          subscriptionId: subscriptionId,
          sequence: 0,
          messages: [actionMessage('target')],
        ),
      );
}

class _Preferences extends AppPreferencesStore {
  _Preferences(this.saved);
  AppPreferences saved;
  @override
  Future<AppPreferences?> read() async => saved;
  @override
  Future<void> write(AppPreferences value) async => saved = value;
}

DesktopShell _shell(WidgetTester tester) =>
    tester.widget<DesktopShell>(find.byType(DesktopShell));

void main() {
  useGenericPlatform();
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

  Future<void> openMenu(WidgetTester tester) async {
    await tester.tap(
      find.byKey(const ValueKey('message-body-target')),
      buttons: kSecondaryMouseButton,
    );
    await tester.pumpAndSettle();
    expect(find.text('Edit message'), findsOneWidget);
  }

  void prepareAttachments(WidgetTester tester) {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    const methods = MethodChannel('dev.slopbot.desktop_services/methods');
    const events = MethodChannel('dev.slopbot.desktop_services/events');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(methods, (call) async {
      if (call.method == 'files.pick') {
        return [
          {
            'name': 'notes.txt',
            'mime': 'text/plain',
            'bytes': Uint8List.fromList([1, 2, 3]),
          },
        ];
      }
      return null;
    });
    messenger.setMockMethodCallHandler(events, (_) async => null);
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
      messenger.setMockMethodCallHandler(methods, null);
      messenger.setMockMethodCallHandler(events, null);
      debugDefaultTargetPlatformOverride = null;
    });
  }

  Future<void> stageAttachment(WidgetTester tester) async {
    await tester.tap(findGlassTooltip('Attach files'));
    await tester.pumpAndSettle();
    expect(find.text('notes.txt'), findsOneWidget);
  }

  Future<void> sendAttachment(WidgetTester tester, _Backend owner) async {
    expect(find.text('notes.txt'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('send-message')));
    await tester.pumpAndSettle();
    expect(owner.attachments, hasLength(1));
    final (room, name, mime, bytes) = owner.attachments.single;
    expect((room, name, mime), (firstRoom.id, 'notes.txt', 'text/plain'));
    expect(bytes, [1, 2, 3]);
    expect(find.text('notes.txt'), findsNothing);
    expect(tester.takeException(), isNull);
  }

  Future<void> finishAttachments(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
    debugDefaultTargetPlatformOverride = null;
  }

  for (final failed in [false, true]) {
    genericTestWidgets(
      '${failed ? 'removing a failed sign-in' : 'signing out a background account'} preserves the active staged attachment',
      (tester) async {
        prepare(tester);
        prepareAttachments(tester);
        final first = _Backend('@a:test'), second = _Backend('@b:test');
        var removed = false;
        await tester.pumpWidget(
          BloatApp(
            desktopServices: TestDesktop(),
            initialBackends: failed ? const [] : [first, second],
            loadAccounts: !failed
                ? null
                : () async => [
                    AccountRestoreRequest(
                      id: first.userId,
                      userId: first.userId,
                      restore: () async => first,
                    ),
                    AccountRestoreRequest(
                      id: second.userId,
                      userId: second.userId,
                      restore: () async =>
                          throw const ChatFailure('Session expired'),
                      removeSavedSignIn: () async => removed = true,
                    ),
                  ],
          ),
        );
        await tester.pumpAndSettle();
        final owner = _shell(tester).controller;
        final navigationIntent = owner.navigationIntent;
        await stageAttachment(tester);
        await tester.tap(find.byKey(ValueKey(('account-menu', second.userId))));
        await tester.pumpAndSettle();
        await tester.tap(
          find.text(
            failed ? 'Remove saved sign-in' : 'Sign out of this account',
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(
          find.widgetWithText(
            BloatButton,
            failed ? 'Remove saved sign-in' : 'Sign out',
          ),
        );
        await tester.pumpAndSettle();
        expect(_shell(tester).controller, same(owner));
        expect(owner.navigationIntent, navigationIntent);
        expect(_shell(tester).navigation!.accounts, hasLength(1));
        expect(find.byKey(const ValueKey('sending-account')), findsNothing);
        expect(first.logouts, 0);
        expect(second.logouts, failed ? 0 : 1);
        expect(removed, failed);
        await sendAttachment(tester, first);
        expect(second.attachments, isEmpty);
        await finishAttachments(tester);
      },
    );
  }

  genericTestWidgets(
    'a second catalog entry preserves the active staged attachment',
    (tester) async {
      prepare(tester);
      prepareAttachments(tester);
      final first = _Backend('@a:test'), second = _Backend('@b:test');
      final controller = ChatController(first)..start();
      final other = ChatController(second)..start();
      final navigation = AccountNavigation()
        ..updateAccounts([
          AccountView(
            id: first.userId,
            userId: first.userId,
            controller: controller,
          ),
        ]);
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox());
        await tester.pumpAndSettle();
        navigation.dispose();
        await controller.dispose();
        await other.dispose();
      });
      await tester.pumpWidget(
        BloatApplication(
          home: ListenableBuilder(
            listenable: navigation,
            builder: (context, _) => DesktopShell(
              controller: navigation.active!.controller!,
              navigation: navigation,
              onLogout: () async {},
              onToggleTheme: () {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('sending-account')), findsNothing);
      await stageAttachment(tester);
      navigation.updateAccounts([
        ...navigation.accounts,
        AccountView(
          id: second.userId,
          userId: second.userId,
          controller: other,
        ),
      ]);
      await tester.pumpAndSettle();
      expect(_shell(tester).controller, same(controller));
      expect(find.text('Sending as ${first.userId}'), findsOneWidget);
      await sendAttachment(tester, first);
      expect(second.attachments, isEmpty);
      await finishAttachments(tester);
    },
  );

  genericTestWidgets('late preferred restore preserves a staged attachment', (
    tester,
  ) async {
    prepare(tester);
    prepareAttachments(tester);
    final first = _Backend('@a:test'), later = _Backend('@b:test');
    final gate = Completer<ChatBackend?>();
    await tester.pumpWidget(
      BloatApp(
        desktopServices: TestDesktop(),
        preferencesStore: _Preferences(
          AppPreferences(selectedAccountId: later.userId),
        ),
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
    expect(
      _shell(tester).navigation!.account(later.userId)!.controller,
      isNull,
    );
    await stageAttachment(tester);
    expect(owner.composerEditRevision, greaterThan(0));
    gate.complete(later);
    await tester.pumpAndSettle();
    expect(_shell(tester).controller, same(owner));
    expect(
      _shell(tester).navigation!.accounts
          .where((account) => account.controller != null),
      hasLength(2),
    );
    await sendAttachment(tester, first);
    expect(later.attachments, isEmpty);
    await finishAttachments(tester);
  });

  for (final action in [
    'Reply',
    'Edit message',
    'Cancel reply',
    'Open menu',
    'Send draft',
    'Create poll',
  ]) {
    genericTestWidgets(
      'late preferred restore preserves explicit composer action: $action',
      (tester) async {
        prepare(tester);
        final first = _Backend(
          '@a:test',
          savedReply: action == 'Cancel reply',
          savedDraft: action == 'Send draft',
        );
        if (action == 'Send draft') {
          first.sendGate = Completer<void>();
          addTearDown(() {
            if (!first.sendGate!.isCompleted) first.sendGate!.complete();
          });
        }
        final later = _Backend('@b:test');
        final gate = Completer<ChatBackend?>();
        await tester.pumpWidget(
          BloatApp(
            preferencesStore: _Preferences(
              AppPreferences(selectedAccountId: later.userId),
            ),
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
        expect(owner.navigationIntent, 0);
        expect(owner.composerEditRevision, 0);
        if (action == 'Send draft') {
          await tester.tap(find.byKey(const ValueKey('send-message')));
          await tester.pump();
        } else if (action == 'Create poll') {
          expect(findGlassTooltip('Create poll'), findsNothing);
          await tester.enterText(
            find.byKey(const ValueKey('message-input')),
            '/poll',
          );
          await tester.pump();
          await tester.tap(find.byKey(const ValueKey('send-message')));
          await tester.pumpAndSettle();
          expect(find.text('Create a poll'), findsOneWidget);
        } else if (action == 'Cancel reply') {
          await tester.tap(findGlassTooltip('Cancel reply (Escape)'));
          await tester.pumpAndSettle();
          expect(owner.compositionFor(firstRoom.id), isNull);
        } else {
          await openMenu(tester);
          if (action != 'Open menu') {
            await tester.tap(find.text(action));
            await tester.pumpAndSettle();
            expect(owner.compositionFor(firstRoom.id), isNotNull);
          }
        }
        // No typing or room navigation is needed to claim this interaction.
        expect(owner.navigationIntent, 0);
        gate.complete(later);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(_shell(tester).controller, same(owner));
        if (action == 'Create poll') {
          expect(find.text('Create a poll'), findsOneWidget);
          await tester.tap(find.text('Cancel'));
          await tester.pumpAndSettle();
          expect(_shell(tester).controller, same(owner));
        }
        if (action == 'Send draft') {
          expect(owner.draftFor(firstRoom.id), 'Restored draft');
          first.sendGate!.complete();
          await tester.pumpAndSettle();
          expect(owner.draftFor(firstRoom.id), isEmpty);
        }
        if (action == 'Open menu') {
          await tester.tap(find.text('Edit message'));
          await tester.pumpAndSettle();
          expect(
            owner.compositionFor(firstRoom.id)?.kind,
            CompositionKind.edit,
          );
        }
        if (action == 'Edit message' || action == 'Open menu') {
          expect(find.text('Editing your message'), findsOneWidget);
          expect(
            tester
                .widget<BloatTextField>(
                  find.byKey(const ValueKey('message-input')),
                )
                .controller!
                .text,
            'Original text',
          );
        }
      },
    );
  }

  genericTestWidgets(
    'late preferred restore preserves an open attachment picker',
    (tester) async {
      prepare(tester);
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      const methods = MethodChannel('dev.slopbot.desktop_services/methods');
      const events = MethodChannel('dev.slopbot.desktop_services/events');
      final messenger = tester.binding.defaultBinaryMessenger;
      final picker = Completer<List<Map<String, Object>>>();
      var pickerOpened = false;
      messenger.setMockMethodCallHandler(methods, (call) async {
        if (call.method == 'files.pick') {
          pickerOpened = true;
          return picker.future;
        }
        return null;
      });
      messenger.setMockMethodCallHandler(events, (_) async => null);
      addTearDown(() async {
        if (!picker.isCompleted) picker.complete([]);
        await tester.pumpWidget(const SizedBox());
        await tester.pumpAndSettle();
        messenger.setMockMethodCallHandler(methods, null);
        messenger.setMockMethodCallHandler(events, null);
        debugDefaultTargetPlatformOverride = null;
      });
      final first = _Backend('@a:test'), later = _Backend('@b:test');
      final gate = Completer<ChatBackend?>();
      await tester.pumpWidget(
        BloatApp(
          desktopServices: TestDesktop(),
          preferencesStore: _Preferences(
            AppPreferences(selectedAccountId: later.userId),
          ),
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
      await tester.tap(findGlassTooltip('Attach files'));
      await tester.pump();
      expect(pickerOpened, isTrue);
      gate.complete(later);
      await tester.pumpAndSettle();
      expect(_shell(tester).controller, same(owner));
      picker.complete([
        {'name': 'notes.txt', 'mime': 'text/plain', 'bytes': Uint8List(1)},
      ]);
      await tester.pumpAndSettle();
      expect(find.text('notes.txt'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
      debugDefaultTargetPlatformOverride = null;
    },
  );

  genericTestWidgets(
    'restored composition does not claim fresh user interaction',
    (tester) async {
      prepare(tester);
      final first = _Backend('@a:test', savedReply: true);
      final later = _Backend('@b:test');
      final gate = Completer<ChatBackend?>();
      await tester.pumpWidget(
        BloatApp(
          preferencesStore: _Preferences(
            AppPreferences(selectedAccountId: later.userId),
          ),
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
      expect(owner.compositionFor(firstRoom.id), isNotNull);
      expect(owner.composerEditRevision, 0);
      gate.complete(later);
      await tester.pumpAndSettle();
      expect(_shell(tester).controller.backend, same(later));
    },
  );
}
