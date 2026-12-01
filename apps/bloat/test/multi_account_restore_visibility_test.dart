import 'dart:async';

import 'package:bloat/app/bloat_app.dart';
import 'package:bloat/app/connected_account.dart';
import 'package:bloat/app/desktop_shell.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/attachment_drop_state.dart';
import 'package:bloat/core/chat_backend.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/workspace.dart';
import 'package:bloat/features/about/licenses_panel.dart';
import 'package:bloat/features/auth/login_screen.dart';
import 'package:bloat/platform/desktop_services.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'notification_coordinator_test.dart' show TestDesktop;
import 'read_coordinator_test.dart' show ReadTestBackend;
import 'read_state_test.dart' show ids, message, room;
import 'support/glass_finders.dart';
import 'support/generic_platform.dart';

class _Backend extends ReadTestBackend {
  _Backend(this.userId)
    : super(initialWorkspace: WorkspaceSnapshot(selectedRoomId: room().id));
  @override
  final String userId;
  @override
  Stream<RoomListUpdate> watchRooms() => Stream.value(
    RoomListUpdate(rooms: [current], status: ConnectionStatus.online),
  );
  @override
  Stream<TimelineBatch> watchTimeline(String roomId, int subscriptionId) =>
      Stream.value(
        TimelineBatch(
          subscriptionId: subscriptionId,
          sequence: 0,
          messages: ids.map(message).toList(),
          readEventId: r'$z',
          fullyReadEventId: r'$z',
          readStartKnown: true,
        ),
      );
}

class _Desktop extends TestDesktop {
  final drops = <({String? context, int epoch})>[];
  @override
  Future<void> setAttachmentDropContext({
    required String? context,
    required int epoch,
  }) async {
    drops.add((context: context, epoch: epoch));
  }
}

DesktopShell _shell(WidgetTester tester) =>
    tester.widget<DesktopShell>(find.byType(DesktopShell, skipOffstage: false));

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

  genericTestWidgets(
    'first catalog restore enables reads and attachment drops',
    (tester) async {
      prepare(tester);
      final backend = _Backend('@a:test');
      final desktop = _Desktop()
        ..current = const DesktopStatus(permission: 'denied', focused: true);
      await tester.pumpWidget(
        BloatApp(
          desktopServices: desktop,
          loadAccounts: () async => [
            AccountRestoreRequest(
              id: backend.userId,
              userId: backend.userId,
              restore: () async => backend,
            ),
          ],
        ),
      );
      await tester.pumpAndSettle();
      final owner = _shell(tester).controller;
      expect(owner.conversationObscured.value, isFalse);
      expect(owner.attachmentDrops.current, isNotNull);
      expect(
        desktop.drops.last.context,
        owner.attachmentDrops.current!.context,
      );
      await tester.pump(const Duration(milliseconds: 600));
      await tester.pump(const Duration(milliseconds: 250));
      expect(backend.calls, isNotEmpty);
      expect(backend.calls.last.$1, room().id);
    },
  );

  genericTestWidgets('add account completion removes its route beneath About', (
    tester,
  ) async {
    prepare(tester);
    final first = _Backend('@a:test'), second = _Backend('@b:test');
    final signingIn = Completer<ChatBackend>();
    await tester.pumpWidget(
      BloatApp(
        initialBackends: [first],
        signIn: ({required homeserver, required username, required password}) =>
            signingIn.future,
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('add-account')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(BloatTextFormField).at(1), '@b:test');
    await tester.enterText(
      find.byType(BloatTextFormField).at(2),
      'fixture-only',
    );
    await tester.ensureVisible(find.text('Sign in'));
    await tester.tap(find.text('Sign in'));
    await tester.pump();
    await tester.ensureVisible(findGlassTooltip('About Bloat'));
    await tester.tap(findGlassTooltip('About Bloat'));
    await tester.pump();
    expect(find.byType(LicensesPanel), findsOneWidget);
    signingIn.complete(second);
    // About may still be loading its asset bundle; finish route animations
    // without requiring its unrelated progress indicator to settle.
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byType(LicensesPanel), findsOneWidget);
    expect(find.byType(LoginScreen, skipOffstage: false), findsNothing);
    expect(_shell(tester).controller.backend, same(second));
    expect(_shell(tester).controller.conversationObscured.value, isTrue);
    Navigator.of(tester.element(find.byType(LicensesPanel))).pop();
    await tester.pumpAndSettle();
    expect(_shell(tester).controller.conversationObscured.value, isFalse);
    await tester.tap(find.byKey(const ValueKey('add-account')));
    await tester.pumpAndSettle();
    expect(find.byType(LoginScreen), findsOneWidget);
  });

  for (final adding in [false, true]) {
    genericTestWidgets(
      'a sign-in saved before a storage error opens its account${adding ? ' beside another' : ''}',
      (tester) async {
        prepare(tester);
        final existing = _Backend('@a:test'), saved = _Backend('@saved:test');
        final catalog = [
          if (adding)
            AccountRestoreRequest(
              id: 'existing-store',
              userId: existing.userId,
              restore: () async => existing,
            ),
        ];
        var attempts = 0;
        await tester.pumpWidget(
          BloatApp(
            loadAccounts: () async => List.of(catalog),
            signIn:
                ({
                  required homeserver,
                  required username,
                  required password,
                }) async {
                  attempts++;
                  // The registry committed the account before a later secure
                  // write failed, so the sign-in reports a storage error.
                  catalog.add(
                    AccountRestoreRequest(
                      id: 'saved-store',
                      userId: saved.userId,
                      restore: () async => saved,
                    ),
                  );
                  throw const ChatFailure(
                    'Secure storage is in use. Retry when it is available.',
                    kind: ChatFailureKind.storage,
                    retryable: true,
                  );
                },
          ),
        );
        await tester.pumpAndSettle();
        if (adding) {
          await tester.tap(find.byKey(const ValueKey('add-account')));
          await tester.pumpAndSettle();
        }
        expect(find.byType(LoginScreen), findsOneWidget);
        await tester.enterText(
          find.byType(BloatTextFormField).at(1),
          '@saved:test',
        );
        await tester.enterText(
          find.byType(BloatTextFormField).at(2),
          'fixture-only',
        );
        await tester.ensureVisible(find.text('Sign in'));
        await tester.tap(find.text('Sign in'));
        await tester.pumpAndSettle();
        expect(attempts, 1);
        final account = _shell(tester).navigation!.account('saved-store');
        expect(account?.controller?.backend, same(saved));
        expect(account!.restoring, isFalse);
      },
    );
  }

  genericTestWidgets(
    'a drop that no destination accepts is closed, and a current one is left',
    (tester) async {
      prepare(tester);
      final backend = _Backend('@a:test');
      final desktop = _Desktop()
        ..current = const DesktopStatus(permission: 'denied', focused: true);
      await tester.pumpWidget(
        BloatApp(
          desktopServices: desktop,
          loadAccounts: () async => [
            AccountRestoreRequest(
              id: backend.userId,
              userId: backend.userId,
              restore: () async => backend,
            ),
          ],
        ),
      );
      await tester.pumpAndSettle();
      final owner = _shell(tester).controller;
      final closed = <String>[];
      DesktopFilesDropped drop(String id, AttachmentDropDestination at) =>
          DesktopFilesDropped([
            DesktopFile.decode(
              {'id': id, 'name': '$id.txt', 'mime': 'text/plain', 'size': 1},
              read: (_, _, _) async => Uint8List(1),
              close: (id) async => closed.add(id),
            ),
          ], context: DesktopDropContext(context: at.context, epoch: at.epoch));
      final stale = owner.attachmentDrops.current!;
      // Native code read the files for this destination, which then moved on
      // before Bloat received them.
      final reveal = owner.obscureConversation();
      reveal();
      desktop.eventStream.add(drop('stale', stale));
      await tester.pump();
      expect(closed, ['stale']);
      desktop.eventStream.add(drop('current', owner.attachmentDrops.current!));
      await tester.pump();
      expect(closed, ['stale']);
    },
  );
}
