import 'dart:async';

import 'package:bloat/app/message_warning_icon.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/account_backend.dart';
import 'package:bloat/core/account_navigation.dart';
import 'package:bloat/core/chat_backend.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/maintenance_backend.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/room_directory_backend.dart';
import 'package:bloat/core/thread_backend.dart';
import 'package:bloat/features/account/account_panel.dart';
import 'package:bloat/features/rooms/room_directory_dialog.dart';
import 'package:bloat/features/search/cached_search_dialog.dart';
import 'package:bloat/features/timeline/irc_message_row.dart';
import 'package:bloat/features/timeline/message_actions.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';

import 'cached_search_widget_test.dart' show SearchFake;
import 'chat_controller_test.dart' show firstRoom;
import 'message_warning_icon_test.dart' show message;
import 'room_directory_widget_test.dart' show DirectoryFake;
import 'thread_panes_test.dart' show settleController;
import 'verification_dialog_test.dart' show TestVerification, code;
import 'support/generic_platform.dart';

class UserVerificationFixture extends DirectoryFake
    implements
        UserVerificationBackend,
        AccountBackend,
        CachedSearchBackend,
        ConcurrentTimelineBackend,
        ThreadBackend {
  UserVerificationFixture(this.localUser);
  final String localUser;
  final requests = <String>[];
  final verification = TestVerification();
  final search = SearchFake();
  Completer<VerificationSession>? requestGate;
  Object? requestError;
  var securityLookups = 0;
  ChatBackend? timelineView;

  @override
  String get userId => localUser;
  @override
  bool get isPreview => false;
  int roomCancellations = 0, timelineCancellations = 0;
  @override
  Stream<RoomListUpdate> watchRooms() => Stream.multi((updates) {
    updates.addSync(
      const RoomListUpdate(rooms: [firstRoom], status: ConnectionStatus.online),
    );
    updates.onCancel = () {
      roomCancellations++;
    };
  });
  @override
  Stream<TimelineBatch> watchTimeline(String roomId, int subscriptionId) {
    openedRooms.add(roomId);
    return Stream.multi((updates) {
      updates.addSync(
        TimelineBatch(
          subscriptionId: subscriptionId,
          sequence: 0,
          messages: [
            message('peer', MessageAuthenticity.authenticityNotGuaranteed),
          ],
        ),
      );
      updates.onCancel = () {
        timelineCancellations++;
      };
    });
  }

  @override
  final ValueNotifier<String?> accountWarning = ValueNotifier<String?>(null);
  @override
  Future<ChatBackend> createTimelineView() async => timelineView!;
  @override
  Stream<TimelineBatch> watchThread(
    String roomId,
    int subscriptionId,
    String rootEventId, {
    String? eventId,
  }) => watchTimeline(roomId, subscriptionId);
  @override
  Future<void> sendThreadText(
    String roomId,
    String rootEventId,
    String body,
  ) async {}
  @override
  Future<void> markThreadRead(
    String roomId,
    String rootEventId,
    String eventId,
    bool public,
  ) async {}
  @override
  Future<VerificationSession> requestUserVerification(String userId) async {
    requests.add(userId);
    if (requestError case final error?) throw error;
    return requestGate?.future ?? verification;
  }

  @override
  Future<SecurityInfo> securityStatus() async {
    securityLookups++;
    return const SecurityInfo(
      deviceId: 'LOCAL-DEVICE',
      verified: false,
      recovery: 'Disabled',
      backup: 'Unknown',
      hasIdentity: true,
    );
  }

  @override
  Future<VerificationSession> requestVerification() async => verification;
  @override
  Future<void> recoverKeys(String key) async {}
  @override
  Future<String> enableRecovery() async => 'test-only-recovery';
  @override
  Stream<CachedSearchSnapshot> searchCachedMessages(
    String query, {
    String? roomId,
    bool oldestFirst = false,
  }) => search.searchCachedMessages(
    query,
    roomId: roomId,
    oldestFirst: oldestFirst,
  );
}

class RestrictedVerificationView extends UserVerificationFixture {
  RestrictedVerificationView(super.localUser);
  @override
  Future<VerificationSession> requestUserVerification(String userId) async {
    requests.add(userId);
    throw StateError('A timeline view cannot verify an account.');
  }

  @override
  Future<SecurityInfo> securityStatus() async {
    securityLookups++;
    throw StateError('A timeline view cannot access account security.');
  }
}

void main() {
  useGenericPlatform();
  late UserVerificationFixture backend;
  late ChatController controller;
  final cleanups = <Future<void> Function()>[];

  void verificationTest(String description, WidgetTesterCallback body) {
    genericTestWidgets(description, (tester) async {
      try {
        await body(tester);
      } finally {
        // Complete fake streams while their owning test zone is still active.
        await tester.pumpWidget(const SizedBox());
        for (final cleanup in cleanups.reversed) {
          await cleanup();
        }
        cleanups.clear();
      }
    });
  }

  Future<void> open(WidgetTester tester, {Widget Function()? home}) async {
    tester.view.physicalSize = const Size(1000, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    backend = UserVerificationFixture('@local:a.test');
    controller = ChatController(backend)..start();
    await controller.selectRoom(firstRoom);
    await tester.pumpWidget(
      BloatApplication(
        home: CupertinoPageScaffold(child: home?.call() ?? row(controller)),
      ),
    );
    await tester.pumpAndSettle();
    cleanups.add(() async {
      if (backend.requestGate case final gate? when !gate.isCompleted) {
        gate.complete(backend.verification);
      }
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      await settleController(tester, controller.dispose());
      expect(backend.roomCancellations, 1);
      expect(backend.timelineCancellations, greaterThanOrEqualTo(1));
      await backend.verification.updates.close();
      for (final stream in backend.search.streams) {
        unawaited(stream.close());
      }
      backend.accountWarning.dispose();
    });
  }

  Future<void> openRequest(WidgetTester tester) async {
    await tester.tap(
      find.byKey(const ValueKey('message-body-peer')),
      buttons: kSecondaryMouseButton,
    );
    await tester.pumpAndSettle();
    expect(controller.conversationObscured.value, isTrue);
    await tester.tap(find.text('Verify user…'));
    await tester.pumpAndSettle();
    expect(backend.requests, isEmpty);
    expect(find.text('Your account: @local:a.test'), findsOneWidget);
    expect(find.text('Verify: @alice:test'), findsOneWidget);
    expect(find.textContaining('direct conversation'), findsOneWidget);
  }

  Future<void> startRequest(WidgetTester tester) async {
    await openRequest(tester);
    await tester.tap(find.text('Send request'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
  }

  verificationTest(
    'a never-verified sender has neutral details and no inline warning',
    (tester) async {
      await open(
        tester,
        home: () => row(
          controller,
          authenticity: MessageAuthenticity.unverifiedIdentity,
        ),
      );
      expect(find.byType(MessageWarningIcon), findsNothing);
      await tester.tap(
        find.byKey(const ValueKey('message-body-peer')),
        buttons: kSecondaryMouseButton,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Message security…'));
      await tester.pumpAndSettle();
      expect(find.text('Sender verification for this message'), findsOneWidget);
      expect(
        find.textContaining('after you verify the sender'),
        findsOneWidget,
      );
      expect(find.text('Your account: @local:a.test'), findsOneWidget);
      expect(
        find.byIcon(CupertinoIcons.exclamationmark_triangle),
        findsNothing,
      );
      expect(backend.requests, isEmpty);
    },
  );

  verificationTest(
    'sender verification is explicit, scoped, and needs both SAS confirmations',
    (tester) async {
      await open(tester);
      await startRequest(tester);
      expect(backend.requests, ['@alice:test']);
      expect(backend.verification.confirmations, 0);
      expect(find.text('Verify this device'), findsNothing);
      backend.verification.updates.add(code);
      await tester.pumpAndSettle();
      expect(find.textContaining('trusted channel'), findsOneWidget);
      expect(find.text('1234   5678   9012'), findsOneWidget);
      expect(backend.verification.confirmations, 0);
      await tester.tap(find.text('They match'));
      await tester.pump();
      expect(backend.verification.confirmations, 1);
      expect(find.text('Waiting for verification to finish…'), findsOneWidget);
      expect(find.text('Verification completed'), findsNothing);
      backend.verification.updates.add(const VerificationState(stage: 'done'));
      await tester.pumpAndSettle();
      expect(find.text('Verification completed'), findsOneWidget);
      expect(
        find.textContaining('Message warnings may still need'),
        findsOneWidget,
      );
      expect(controller.conversationObscured.value, isTrue);
      await tester.tap(find.text('Done'));
      await tester.pumpAndSettle();
      expect(controller.conversationObscured.value, isFalse);
      expect(backend.verification.cancellations, isEmpty);
    },
  );

  verificationTest(
    'thread verification and account security use root owner, not restricted view',
    (tester) async {
      await open(tester);
      final view = RestrictedVerificationView(backend.userId);
      backend.timelineView = view;
      await controller.selectRoom(firstRoom);
      await controller.openThread(firstRoom, r'$root');
      final pane = controller.threadPanel.value!;
      expect(pane.backend, same(view));
      expect(
        pane.backendForMessage(
          message('peer', MessageAuthenticity.authenticityNotGuaranteed),
        ),
        same(view),
      );
      await tester.pumpWidget(
        BloatApplication(home: CupertinoPageScaffold(child: row(pane))),
      );
      await tester.pumpAndSettle();
      cleanups.add(() async {
        await view.verification.updates.close();
        view.accountWarning.dispose();
      });
      await startRequest(tester);
      expect(backend.requests, ['@alice:test']);
      expect(view.requests, isEmpty);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      await tester.tap(find.byType(MessageWarningIcon));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Account security…'));
      await tester.pumpAndSettle();
      expect(backend.securityLookups, 1);
      expect(view.securityLookups, 0);
      expect(controller.conversationObscured.value, isTrue);
      expect(tester.takeException(), isNull);
    },
  );

  verificationTest(
    'request retains original account when underlying account changes',
    (tester) async {
      final alternate = UserVerificationFixture('@local:b.test');
      final otherController = ChatController(alternate)..start();
      late ValueNotifier<ChatController> selected;
      await open(
        tester,
        home: () {
          selected = ValueNotifier(controller);
          return ValueListenableBuilder<ChatController>(
            valueListenable: selected,
            builder: (_, current, _) => row(current),
          );
        },
      );
      cleanups.add(() async {
        selected.dispose();
        await settleController(tester, otherController.dispose());
        await alternate.verification.updates.close();
        alternate.accountWarning.dispose();
      });
      await openRequest(tester);
      selected.value = otherController;
      await tester.pump();
      await tester.tap(find.text('Send request'));
      await tester.pump();
      expect(backend.requests, ['@alice:test']);
      expect(alternate.requests, isEmpty);
      expect(find.text('Your account: @local:a.test'), findsOneWidget);
      expect(find.text('Your account: @local:b.test'), findsNothing);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(backend.verification.cancellations, [false]);
      expect(controller.conversationObscured.value, isFalse);
    },
  );

  verificationTest(
    'cancel pending request dismisses immediately and cancels late session',
    (tester) async {
      await open(tester);
      backend.requestGate = Completer<VerificationSession>();
      await startRequest(tester);
      expect(controller.conversationObscured.value, isTrue);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(controller.conversationObscured.value, isFalse);
      expect(find.text('Send request'), findsNothing);
      backend.requestGate!.complete(backend.verification);
      await tester.pumpAndSettle();
      expect(backend.verification.cancellations, [false]);
      expect(backend.verification.confirmations, 0);
      expect(find.byType(VerificationDialog), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  verificationTest(
    'request failure is sanitized and actionable errors remain retryable',
    (tester) async {
      await open(tester);
      backend.requestError = StateError('private homeserver credentials');
      await startRequest(tester);
      expect(
        find.textContaining('private homeserver credentials'),
        findsNothing,
      );
      expect(
        find.textContaining('Could not start verification'),
        findsOneWidget,
      );
      backend.requestError = const ChatFailure(
        'Verify this device or restore your recovery key first.',
      );
      await tester.tap(find.text('Send request'));
      await tester.pumpAndSettle();
      expect(
        find.text('Verify this device or restore your recovery key first.'),
        findsOneWidget,
      );
      backend.requestError = null;
      await tester.tap(find.text('Send request'));
      await tester.pump();
      expect(backend.requests, hasLength(3));
      expect(find.byType(VerificationDialog), findsOneWidget);
      expect(backend.verification.confirmations, 0);
    },
  );

  verificationTest(
    'other-user mismatch cancels once without confirming trust',
    (tester) async {
      await open(tester);
      await startRequest(tester);
      backend.verification.updates.add(code);
      await tester.pumpAndSettle();
      await tester.tap(find.text('They don’t match'));
      await tester.pumpAndSettle();
      expect(backend.verification.cancellations, [true]);
      expect(backend.verification.confirmations, 0);
      expect(controller.conversationObscured.value, isFalse);
    },
  );

  verificationTest('joined member action excludes self and invitees', (
    tester,
  ) async {
    await open(
      tester,
      home: () {
        backend.people = const [
          RoomPerson(id: '@alice:test', name: 'Alice', membership: 'join'),
          RoomPerson(id: '@local:a.test', name: 'Me', membership: 'join'),
          RoomPerson(
            id: '@invited:test',
            name: 'Invited',
            membership: 'invite',
          ),
        ];
        return RoomDirectoryDialog(
          backend: backend,
          controller: controller,
          room: firstRoom,
        );
      },
    );
    expect(find.text('Verify user…'), findsOneWidget);
    await tester.tap(find.text('Verify user…'));
    await tester.pumpAndSettle();
    expect(backend.requests, isEmpty);
    expect(find.text('Your account: @local:a.test'), findsOneWidget);
    expect(find.text('Verify: @alice:test'), findsOneWidget);
    expect(controller.conversationObscured.value, isTrue);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(controller.conversationObscured.value, isFalse);
  });

  verificationTest(
    'provenance details preserve read obscuring through replacement actions',
    (tester) async {
      await open(tester);
      await tester.tap(find.byType(MessageWarningIcon));
      await tester.pumpAndSettle();
      expect(find.text('Message security'), findsOneWidget);
      expect(find.text('Sender: @alice:test'), findsOneWidget);
      expect(find.text('Your account: @local:a.test'), findsOneWidget);
      expect(find.textContaining('may not clear this warning'), findsOneWidget);
      expect(find.textContaining('stronger key information'), findsOneWidget);
      expect(controller.conversationObscured.value, isTrue);
      await tester.tap(find.text('Account security…'));
      await tester.pumpAndSettle();
      expect(find.text('Account settings'), findsOneWidget);
      expect(find.text('Message security', skipOffstage: false), findsNothing);
      expect(backend.securityLookups, 1);
      expect(controller.conversationObscured.value, isTrue);
      await tester.tap(find.text('Done').last);
      await tester.pumpAndSettle();
      expect(controller.conversationObscured.value, isFalse);
      await tester.tap(find.byType(MessageWarningIcon));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Verify user…'));
      await tester.pumpAndSettle();
      expect(find.text('Message security', skipOffstage: false), findsNothing);
      expect(controller.conversationObscured.value, isTrue);
      backend.requestGate = Completer<VerificationSession>();
      await tester.tap(find.text('Send request'));
      await tester.pump();
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(find.text('Message security'), findsNothing);
      expect(controller.conversationObscured.value, isFalse);
      backend.requestGate!.complete(backend.verification);
      await tester.pumpAndSettle();
      expect(backend.verification.cancellations, [false]);
      expect(tester.takeException(), isNull);
    },
  );

  verificationTest(
    'all-account search warning verifies its result owner, not active account',
    (tester) async {
      final second = UserVerificationFixture('@local:b.test');
      final secondController = ChatController(second)..start();
      final navigation = AccountNavigation();
      await open(
        tester,
        home: () {
          navigation.updateAccounts([
            AccountView(
              id: 'a',
              userId: backend.userId,
              controller: controller,
            ),
            AccountView(
              id: 'b',
              userId: second.userId,
              controller: secondController,
            ),
          ]);
          return CachedSearchDialog(
            backend: backend,
            navigation: navigation,
            accountId: 'a',
          );
        },
      );
      cleanups.add(() async {
        navigation.dispose();
        await settleController(tester, secondController.dispose());
        await second.verification.updates.close();
        for (final stream in second.search.streams) {
          unawaited(stream.close());
        }
        second.accountWarning.dispose();
      });
      await tester.tap(find.byKey(const ValueKey('search-account')));
      await tester.pump();
      await tester.tap(find.text('All accounts'));
      await tester.pump();
      await tester.enterText(
        find.byKey(const ValueKey('cached-search-query')),
        'hello',
      );
      await tester.pump(const Duration(milliseconds: 250));
      second.search.streams.single.add(
        CachedSearchSnapshot(
          results: [
            CachedMessageMatch(
              roomId: firstRoom.id,
              roomName: firstRoom.name,
              eventId: r'$result',
              senderId: '@alice:test',
              body: 'hello',
              timestamp: DateTime(2026),
              authenticity: MessageAuthenticity.unsignedDevice,
            ),
          ],
          scannedEvents: 1,
          scannedRooms: 1,
          complete: true,
          limited: false,
        ),
      );
      backend.search.streams.single.add(
        const CachedSearchSnapshot(
          results: [],
          scannedEvents: 0,
          scannedRooms: 0,
          complete: true,
          limited: false,
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byType(MessageWarningIcon));
      await tester.pumpAndSettle();
      expect(navigation.activeAccountId, 'a');
      expect(find.text('Your account: @local:b.test'), findsOneWidget);
      expect(
        find.textContaining(
          'The sender’s identity has not signed the sending device',
        ),
        findsOneWidget,
      );
      await tester.tap(find.text('Verify user…'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Send request'));
      await tester.pump();
      expect(second.requests, ['@alice:test']);
      expect(backend.requests, isEmpty);
      expect(secondController.conversationObscured.value, isTrue);
      expect(find.byType(CachedSearchDialog), findsOneWidget);
    },
  );
}

Widget row(
  ChatController controller, {
  MessageAuthenticity authenticity =
      MessageAuthenticity.authenticityNotGuaranteed,
}) {
  final peer = message('peer', authenticity);
  return Align(
    alignment: Alignment.topLeft,
    child: MessageActions(
      controller: controller,
      roomId: firstRoom.id,
      message: peer,
      child: MessageRow(
        controller: controller,
        message: peer,
        usernameColumnWidth: 140,
      ),
    ),
  );
}
