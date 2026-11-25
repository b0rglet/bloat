import 'dart:async';

import 'package:bloat/core/account_backend.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/notification_router.dart';
import 'package:bloat/platform/desktop_services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'chat_controller_test.dart' show firstRoom, secondRoom;
import 'message_actions_controller_test.dart' show ActionBackend, actionMessage;
import 'notification_coordinator_test.dart'
    show NotificationTestBackend, TestDesktop;

class AccountNotificationsBackend extends NotificationTestBackend {
  AccountNotificationsBackend(this.id);
  final String id;
  @override
  String get notificationAccountId => id;
  @override
  String get userId => '@$id:test';
}

class RouterDesktop extends TestDesktop {
  int permissionRequests = 0;
  Completer<void>? permissionGate;
  @override
  Future<DesktopStatus> requestNotifications() async {
    permissionRequests++;
    await permissionGate?.future;
    return current = DesktopStatus(
      permission: 'authorized',
      alerts: true,
      preferences: current.preferences,
    );
  }

  Future<void>? accountsGate;
  Future<void>? configurationGate;
  Object? configurationFailure;
  final configurationAttempts = <Map<String, dynamic>>[];
  Future<void>? suspensionGate;
  bool failSuspension = false;
  void Function(int count)? onBadge;
  @override
  Future<T?> invoke<T>(String method, [Map<String, dynamic>? args]) async {
    if (method == 'badge') onBadge?.call(args!['count'] as int);
    if (method == 'accounts') await accountsGate;
    if (method == 'accountPreferences') {
      configurationAttempts.add(Map.of(args!));
      await configurationGate;
    }
    if (method == 'accountPreferences' && configurationFailure != null) {
      throw configurationFailure!;
    }
    if (method == 'suspendNotifications' && args?['suspended'] == true) {
      await suspensionGate;
    }
    if (method == 'suspendNotifications' && failSuspension) {
      throw StateError('Native suspension failed');
    }
    return super.invoke<T>(method, args);
  }
}

class ActionNotificationsBackend extends ActionBackend
    implements NotificationBackend {
  @override
  String get notificationAccountId => 'action';
  @override
  Stream<IncomingMessageNotification> watchNotifications() =>
      const Stream.empty();
  @override
  Future<void> markRoomRead(String roomId, String eventId) async {}
}

class SlowCancellationBackend extends AccountNotificationsBackend {
  SlowCancellationBackend() : super('slow') {
    notifications = StreamController<IncomingMessageNotification>(
      onCancel: () => cancellation.future,
    );
  }
  final cancellation = Completer<void>();
  late final StreamController<IncomingMessageNotification> notifications;
  @override
  Stream<IncomingMessageNotification> watchNotifications() =>
      notifications.stream;
}

void main() {
  late RouterDesktop desktop;
  late NotificationRouter router;
  late AccountNotificationsBackend aBackend, bBackend;
  late ChatController a, b;
  final activated = <String>[];
  final saved = <String, NotificationPreferences>{};
  Object? saveFailure;
  int saveAttempts = 0;
  const enabled = NotificationPreferences(enabled: true);

  void setUpFixture() {
    desktop = RouterDesktop();
    aBackend = AccountNotificationsBackend('a');
    bBackend = AccountNotificationsBackend('b');
    a = ChatController(aBackend);
    b = ChatController(bBackend);
    activated.clear();
    saved.clear();
    saveFailure = null;
    saveAttempts = 0;
    router = NotificationRouter(
      desktop: desktop,
      activateAccount: (id) async {
        activated.add(id);
        router.setActive(id, userInitiated: false);
        return true;
      },
      savePreferences: (id, value) async {
        saveAttempts++;
        if (saveFailure != null) throw saveFailure!;
        saved[id] = value;
      },
    );
  }

  tearDown(() async {
    await router.dispose();
    await a.dispose();
    await b.dispose();
    await aBackend.incoming.close();
    await bBackend.incoming.close();
    await desktop.eventStream.close();
  });
  Future<void> attachBoth() async {
    await router.registerAccounts({'a', 'b'});
    await router.attach('a', a, preferences: enabled);
    await router.attach('b', b, preferences: enabled);
  }

  void incoming(
    AccountNotificationsBackend backend,
    String event, {
    String? root,
  }) {
    backend.incoming.add(
      IncomingMessageNotification(
        roomId: firstRoom.id,
        eventId: event,
        roomName: 'Shared room',
        senderId: '@peer:test',
        senderName: 'Peer',
        timestamp: DateTime.now(),
        body: 'A private message',
        threadRootId: root,
      ),
    );
  }

  void counts(ChatController controller, int count, {bool muted = false}) {
    controller.rooms.value = [
      ChatRoom(
        id: firstRoom.id,
        name: firstRoom.name,
        notificationCount: count,
        notificationMode: muted
            ? RoomNotificationMode.muted
            : RoomNotificationMode.allMessages,
      ),
    ];
  }

  test(
    'new accounts share one first permission prompt without blocking chat',
    () async {
      setUpFixture();
      desktop.current = const DesktopStatus(permission: 'notDetermined');
      final prompt = desktop.permissionGate = Completer<void>();
      await attachBoth();
      expect(desktop.permissionRequests, 1);
      expect(router.forAccount('a')!.status.value.preferences.enabled, isTrue);
      final manual = router.forAccount('b')!.requestPermission();
      expect(desktop.permissionRequests, 1);
      prompt.complete();
      await manual;
      expect(router.forAccount('a')!.status.value.authorized, isTrue);
      expect(router.forAccount('b')!.status.value.authorized, isTrue);
    },
  );

  test(
    'a saved opt-out skips the system prompt on a fresh installation',
    () async {
      setUpFixture();
      desktop.current = const DesktopStatus(permission: 'notDetermined');
      await router.attach(
        'a',
        a,
        preferences: const NotificationPreferences(enabled: false),
      );
      expect(desktop.permissionRequests, 0);
      expect(router.forAccount('a')!.status.value.preferences.enabled, isFalse);
    },
  );

  for (final automatic in [false, true]) {
    testWidgets(
      'notification startup recovers ${automatic ? 'automatically' : 'on refresh'}',
      (tester) async {
        setUpFixture();
        desktop.failStatus = true;
        await router.registerAccounts({'a'});
        final coordinator = await router.attach('a', a, preferences: enabled);
        expect(coordinator.notice.value, isNotNull);
        desktop.failStatus = false;
        if (automatic) {
          await tester.pump(const Duration(seconds: 5));
        } else {
          await coordinator.refresh();
        }
        expect(coordinator.notice.value, isNull);
        incoming(aBackend, 'after-recovery');
        await tester.pump(const Duration(milliseconds: 400));
        expect(desktop.delivered.map((value) => value['event']), [
          'after-recovery',
        ]);
      },
    );
  }

  test(
    'same-room accounts isolate focus, seen markers and native visibility',
    () async {
      setUpFixture();
      desktop.current = const DesktopStatus(
        permission: 'authorized',
        focused: true,
      );
      router.setActive('a', userInitiated: false);
      a.selection.value = firstRoom;
      b.selection.value = firstRoom;
      a.viewAtLiveEnd.value = b.viewAtLiveEnd.value = true;
      await attachBoth();
      incoming(aBackend, 'same-event');
      incoming(bBackend, 'same-event');
      await Future<void>.delayed(const Duration(milliseconds: 400));
      expect(desktop.delivered.map((v) => v['account']), ['b']);
      final views = desktop.calls
          .where((call) => call.$1 == 'view')
          .map((call) => call.$2!);
      expect(
        views.any(
          (value) =>
              value['account'] == 'a' && (value['targets'] as List).isNotEmpty,
        ),
        isTrue,
      );
      expect(
        views
            .where((value) => value['account'] == 'b')
            .every((value) => (value['targets'] as List).isEmpty),
        isTrue,
      );
      incoming(bBackend, 'pending');
      router.setActive('b');
      await Future<void>.delayed(const Duration(milliseconds: 400));
      router.setActive('a');
      await Future<void>.delayed(const Duration(milliseconds: 400));
      expect(
        desktop.delivered.length,
        1,
        reason: 'Viewing B discards its pending notification permanently',
      );
    },
  );

  test('mute, badges, privacy and logout affect only their account', () async {
    setUpFixture();
    await attachBoth();
    final combinedBadge = Completer<void>();
    desktop.onBadge = (count) {
      if (count == 8 && !combinedBadge.isCompleted) combinedBadge.complete();
    };
    counts(a, 3);
    counts(b, 5);
    await combinedBadge.future.timeout(const Duration(seconds: 5));
    expect(desktop.calls.where((c) => c.$1 == 'badge').last.$2!['count'], 8);
    counts(a, 3, muted: true);
    incoming(aBackend, 'muted', root: 'thread');
    incoming(bBackend, 'muted', root: 'thread');
    await Future<void>.delayed(const Duration(milliseconds: 400));
    expect(desktop.delivered.map((v) => v['account']), ['b']);
    expect(
      desktop.calls.where((c) => c.$1 == 'clearRoom').last.$2!['account'],
      'a',
    );
    await router
        .forAccount('a')!
        .preferences(
          const NotificationPreferences(enabled: true, previews: true),
        );
    await router.forAccount('a')!.preferences(enabled);
    expect(saved['a']!.previews, isFalse);
    expect(saved.containsKey('b'), isFalse);
    expect(
      desktop.calls
          .where((c) => c.$1 == 'accountPreferences')
          .last
          .$2!['clearDelivered'],
      isTrue,
    );
    await router.remove('a', logout: true);
    incoming(bBackend, 'still-connected');
    await Future<void>.delayed(const Duration(milliseconds: 400));
    expect(desktop.delivered.last['account'], 'b');
    expect(desktop.calls.where((c) => c.$1 == 'clearAccount').last.$2, {
      'account': 'a',
    });
    expect(desktop.calls.any((c) => c.$1 == 'clearAll'), isFalse);
    expect(desktop.calls.where((c) => c.$1 == 'accounts').last.$2!['ids'], [
      'b',
    ]);
    expect(desktop.calls.where((c) => c.$1 == 'badge').last.$2!['count'], 5);
  });

  test(
    'cold click waits for the target account then routes its event',
    () async {
      setUpFixture();
      desktop.opens.add({
        'account': 'b',
        'room': firstRoom.id,
        'event': 'cold-event',
      });
      router.setActive('a', userInitiated: false);
      await router.registerAccounts({'a', 'b'});
      await router.attach('a', a, preferences: enabled);
      expect(activated, isEmpty);
      await router.attach('b', b, preferences: enabled);
      expect(activated, ['b']);
      expect(b.selection.value, isNull);
      b.rooms.value = [firstRoom];
      await Future<void>.delayed(Duration.zero);
      expect(b.selection.value?.id, firstRoom.id);
      expect(b.notificationEvent.value, 'cold-event');
      expect(a.selection.value, isNull);
      desktop.opens.add({'account': 'unknown', 'room': secondRoom.id});
      desktop.eventStream.add(const NotificationActionsAvailable());
      await Future<void>.delayed(Duration.zero);
      expect(activated, ['b']);
    },
  );

  test('manual navigation fences delayed clicks and account switches cancel queued room opens', () async {
    setUpFixture();
    await attachBoth();
    router.setActive('a', userInitiated: false);
    a.rooms.value = [firstRoom, secondRoom];
    final held = Completer<List<dynamic>>();
    desktop.delayedOpens = held.future;
    desktop.eventStream.add(const NotificationActionsAvailable());
    await a.selectRoom(firstRoom);
    held.complete([
      {'account': 'b', 'room': secondRoom.id},
    ]);
    await Future<void>.delayed(Duration.zero);
    expect(activated, isEmpty);
    desktop.delayedOpens = null;
    desktop.opens.add({'account': 'b', 'room': secondRoom.id});
    desktop.eventStream.add(const NotificationActionsAvailable());
    await Future<void>.delayed(Duration.zero);
    expect(activated, ['b']);
    router.setActive('a');
    b.rooms.value = [secondRoom];
    await Future<void>.delayed(Duration.zero);
    expect(b.selection.value, isNull);
  });

  for (final editDraft in [false, true]) {
    for (final routine in ['none', 'register', 'attach', 'native wakeup']) {
      test(
        'coalesced click keeps its original ${editDraft ? 'composer' : 'navigation'} fence after $routine polling',
        () async {
          setUpFixture();
          await router.registerAccounts({'a', 'b'});
          await router.attach('a', a, preferences: enabled);
          router.setActive('a', userInitiated: false);
          a.rooms.value = [firstRoom, secondRoom];
          await a.selectRoom(firstRoom, userInitiated: false);
          final held = Completer<List<dynamic>>();
          desktop.delayedOpens = held.future;
          desktop.eventStream.add(const NotificationActionsAvailable());
          desktop.opens.add({'account': 'a', 'room': secondRoom.id});
          desktop.eventStream.add(const NotificationActionsAvailable());
          if (editDraft) {
            a.saveComposerText(firstRoom.id, 'Keep writing here');
          } else {
            await a.selectRoom(firstRoom);
          }
          if (routine == 'register') {
            await router.registerAccounts({'a', 'b'});
          } else if (routine == 'attach') {
            await router.attach('b', b, preferences: enabled);
          } else if (routine == 'native wakeup') {
            desktop.eventStream.add(
              const NotificationActionsAvailable(newAction: false),
            );
          }
          desktop.delayedOpens = null;
          held.complete([]);
          await Future<void>.delayed(Duration.zero);
          expect(activated, isEmpty);
          expect(a.selection.value?.id, firstRoom.id);
        },
      );
    }
    test(
      'a genuinely newer coalesced click follows ${editDraft ? 'typing' : 'navigation'}',
      () async {
        setUpFixture();
        await attachBoth();
        a.rooms.value = [firstRoom, secondRoom];
        await a.selectRoom(firstRoom, userInitiated: false);
        final held = Completer<List<dynamic>>();
        desktop.delayedOpens = held.future;
        desktop.eventStream.add(const NotificationActionsAvailable());
        if (editDraft) {
          a.saveComposerText(firstRoom.id, 'Before the latest click');
        } else {
          await a.selectRoom(firstRoom);
        }
        desktop.opens.add({'account': 'a', 'room': secondRoom.id});
        desktop.eventStream.add(const NotificationActionsAvailable());
        desktop.delayedOpens = null;
        held.complete([]);
        await Future<void>.delayed(Duration.zero);
        expect(activated, ['a']);
        expect(a.selection.value?.id, secondRoom.id);
      },
    );
  }

  for (final mode in ['cold wakeup', 'new click', 'old click']) {
    test('early $mode retains its intent through scope publication', () async {
      setUpFixture();
      final gate = Completer<void>();
      desktop.accountsGate = gate.future;
      a.rooms.value = [firstRoom, secondRoom];
      final attaching = router.attach('a', a, preferences: enabled);
      await Future<void>.delayed(Duration.zero);
      if (mode == 'new click') await a.selectRoom(firstRoom);
      desktop.opens.add({'account': 'a', 'room': secondRoom.id});
      desktop.eventStream.add(
        NotificationActionsAvailable(newAction: mode != 'cold wakeup'),
      );
      if (mode == 'old click') await a.selectRoom(firstRoom);
      gate.complete();
      await attaching;
      expect(activated, mode == 'old click' ? isEmpty : ['a']);
      expect(
        a.selection.value?.id,
        mode == 'old click' ? firstRoom.id : secondRoom.id,
      );
    });
  }

  test(
    'new click included in an in-flight drain owns that batch fence',
    () async {
      setUpFixture();
      await attachBoth();
      a.rooms.value = [firstRoom, secondRoom];
      await a.selectRoom(firstRoom, userInitiated: false);
      final held = Completer<List<dynamic>>();
      desktop.delayedOpens = held.future;
      desktop.eventStream.add(const NotificationActionsAvailable());
      a.saveComposerText(firstRoom.id, 'Before the newest click');
      // The native click can be enqueued before it services the first channel
      // request. Its event then reaches Dart before that drain's reply.
      desktop.eventStream.add(const NotificationActionsAvailable());
      desktop.delayedOpens = null;
      held.complete([
        {'account': 'a', 'room': secondRoom.id},
      ]);
      await Future<void>.delayed(Duration.zero);
      expect(activated, ['a']);
      expect(a.selection.value?.id, secondRoom.id);
    },
  );

  for (final edit in [false, true]) {
    for (final handedOff in [false, true]) {
      test(
        '${edit ? 'edit' : 'reply'} selection fences ${handedOff ? 'a handed-off' : 'a delayed'} notification without typing',
        () async {
          setUpFixture();
          final backend = ActionNotificationsBackend();
          final controller = ChatController(backend);
          try {
            await router.attach('action', controller, preferences: enabled);
            controller.rooms.value = [firstRoom];
            await controller.selectRoom(firstRoom, userInitiated: false);
            final held = Completer<List<dynamic>>();
            final action = {'account': 'action', 'room': secondRoom.id};
            if (handedOff) {
              desktop.opens.add(action);
            } else {
              desktop.delayedOpens = held.future;
            }
            desktop.eventStream.add(const NotificationActionsAvailable());
            await Future<void>.delayed(Duration.zero);
            if (edit) {
              controller.beginEdit(firstRoom.id, actionMessage('target'));
            } else {
              controller.beginReply(
                firstRoom.id,
                actionMessage('target', own: false),
              );
            }
            expect(controller.compositionFor(firstRoom.id), isNotNull);
            if (!handedOff) {
              desktop.delayedOpens = null;
              held.complete([action]);
            }
            controller.rooms.value = [firstRoom, secondRoom];
            await Future<void>.delayed(Duration.zero);
            expect(controller.selection.value?.id, firstRoom.id);
          } finally {
            await router.remove('action');
            await controller.dispose();
          }
        },
      );
    }
  }

  test(
    'room navigation after cold capture cancels a slow account open',
    () async {
      setUpFixture();
      desktop.opens.add({'account': 'b', 'room': secondRoom.id});
      await router.registerAccounts({'a', 'b'});
      await router.attach('a', a, preferences: enabled);
      router.setActive('a', userInitiated: false);
      a.rooms.value = [firstRoom];
      await a.selectRoom(firstRoom);
      b.rooms.value = [secondRoom];
      await router.attach('b', b, preferences: enabled);
      expect(activated, isEmpty);
      expect(a.selection.value?.id, firstRoom.id);
      expect(b.selection.value, isNull);
    },
  );

  test('newer OS click cancels another account deferred room open', () async {
    setUpFixture();
    await attachBoth();
    desktop.opens.add({'account': 'b', 'room': secondRoom.id});
    desktop.eventStream.add(const NotificationActionsAvailable());
    await Future<void>.delayed(Duration.zero);
    desktop.opens.add({'account': 'a', 'room': firstRoom.id});
    desktop.eventStream.add(const NotificationActionsAvailable());
    await Future<void>.delayed(Duration.zero);
    b.rooms.value = [secondRoom];
    a.rooms.value = [firstRoom];
    await Future<void>.delayed(Duration.zero);
    expect(activated, ['b', 'a']);
    expect(b.selection.value, isNull);
    expect(a.selection.value?.id, firstRoom.id);
  });

  test('typing after cold capture cancels a slow account open', () async {
    setUpFixture();
    desktop.opens.add({'account': 'b', 'room': secondRoom.id});
    await router.registerAccounts({'a', 'b'});
    await router.attach('a', a, preferences: enabled);
    router.setActive('a', userInitiated: false);
    a.rooms.value = [firstRoom];
    await a.selectRoom(firstRoom, userInitiated: false);
    expect(a.saveComposerText(firstRoom.id, 'A draft in progress'), isTrue);
    b.rooms.value = [secondRoom];
    await router.attach('b', b, preferences: enabled);
    expect(activated, isEmpty);
    expect(b.selection.value, isNull);
  });

  test('typing cancels an account open already waiting for its room', () async {
    setUpFixture();
    await attachBoth();
    router.setActive('a', userInitiated: false);
    a.rooms.value = [firstRoom];
    await a.selectRoom(firstRoom, userInitiated: false);
    desktop.opens.add({'account': 'a', 'room': secondRoom.id});
    desktop.eventStream.add(const NotificationActionsAvailable());
    await Future<void>.delayed(Duration.zero);
    expect(
      a.saveComposerText(firstRoom.id, 'Typing in the visible room'),
      isTrue,
    );
    a.rooms.value = [firstRoom, secondRoom];
    await Future<void>.delayed(Duration.zero);
    expect(a.selection.value?.id, firstRoom.id);
  });

  for (final editAfterClick in [false, true]) {
    test(
      'delayed click uses the draft edit baseline: later edit=$editAfterClick',
      () async {
        setUpFixture();
        await attachBoth();
        router.setActive('a', userInitiated: false);
        a.rooms.value = [firstRoom];
        await a.selectRoom(firstRoom, userInitiated: false);
        expect(a.saveComposerText(firstRoom.id, 'Before click'), isTrue);
        final held = Completer<List<dynamic>>();
        desktop.delayedOpens = held.future;
        desktop.eventStream.add(const NotificationActionsAvailable());
        if (editAfterClick) {
          expect(a.saveComposerText(firstRoom.id, 'After click'), isTrue);
        }
        held.complete([
          {'account': 'b', 'room': secondRoom.id},
        ]);
        await Future<void>.delayed(Duration.zero);
        expect(activated, editAfterClick ? isEmpty : ['b']);
        expect(b.selection.value, isNull);
      },
    );
  }

  test('logout during attach never resurrects the account scope', () async {
    setUpFixture();
    final held = Completer<void>();
    desktop.configurationGate = held.future;
    await router.registerAccounts({'a', 'b'});
    final attaching = router.attach('a', a, preferences: enabled);
    await Future<void>.delayed(Duration.zero);
    await router.remove('a', logout: true);
    held.complete();
    await attaching;
    expect(router.forAccount('a'), isNull);
    expect(desktop.calls.where((c) => c.$1 == 'accounts').last.$2!['ids'], [
      'b',
    ]);
    incoming(aBackend, 'late');
    await Future<void>.delayed(const Duration(milliseconds: 400));
    expect(desktop.delivered, isEmpty);
  });

  for (final previews in [false, true]) {
    for (final failStatus in [false, true]) {
      testWidgets(
        'failed preview save shows effective $previews policy even when status fails: $failStatus',
        (tester) async {
          setUpFixture();
          desktop.current = const DesktopStatus(
            permission: 'authorized',
            alerts: true,
            sound: true,
            badge: true,
          );
          final notifications = await router.attach(
            'a',
            a,
            preferences: enabled.copyWith(previews: !previews),
          );
          final nativeStatus = notifications.status.value;
          saveFailure = StateError('Private registry diagnostic');
          desktop.failStatus = failStatus;
          final next = enabled.copyWith(previews: previews);
          await expectLater(
            notifications.preferences(next),
            throwsA(
              isA<ChatFailure>()
                  .having((e) => e.retryable, 'retryable', true)
                  .having(
                    (e) => e.message,
                    'safe failure message',
                    'Notification settings apply for this session, but could not be saved. Try again.',
                  ),
            ),
          );
          final shown = notifications.status.value;
          expect(shown.preferences.previews, previews);
          expect(shown.permission, nativeStatus.permission);
          expect(shown.focused, nativeStatus.focused);
          expect(shown.alerts, nativeStatus.alerts);
          expect(shown.sound, nativeStatus.sound);
          expect(shown.badge, nativeStatus.badge);
          expect(saved, isEmpty);

          incoming(aBackend, 'after-failed-save');
          await tester.pump(const Duration(milliseconds: 400));
          expect(desktop.delivered, hasLength(1));
          expect(
            (desktop.delivered.single['preferences'] as Map)['previews'],
            previews,
          );

          saveFailure = null;
          desktop.failStatus = false;
          await notifications.preferences(next);
          expect(saveAttempts, 2);
          expect(saved['a']!.toMap(), next.toMap());
          expect(notifications.status.value.preferences.previews, previews);
          await tester.pump(const Duration(milliseconds: 100));
        },
      );
    }
  }

  testWidgets(
    'native configuration failure restores visible policy and retries',
    (tester) async {
      setUpFixture();
      final notifications = await router.attach('a', a, preferences: enabled);
      final failure = StateError('Native configuration failed');
      desktop.configurationFailure = failure;
      desktop.failStatus = true;
      final next = enabled.copyWith(previews: true);
      await expectLater(
        notifications.preferences(next),
        throwsA(same(failure)),
      );
      expect(notifications.status.value.preferences.previews, false);
      expect(saveAttempts, 0);
      incoming(aBackend, 'after-failed-configuration');
      await tester.pump(const Duration(milliseconds: 400));
      expect(
        (desktop.delivered.single['preferences'] as Map)['previews'],
        false,
      );
      desktop.configurationFailure = null;
      desktop.failStatus = false;
      await notifications.preferences(next);
      expect(saved['a']!.previews, true);
      expect(notifications.status.value.preferences.previews, true);
      await tester.pump(const Duration(milliseconds: 100));
    },
  );

  for (final explicitRetry in [false, true]) {
    testWidgets(
      'failed preview cleanup survives ${explicitRetry ? 'an explicit retry' : 'status recovery'}',
      (tester) async {
        setUpFixture();
        final previous = enabled.copyWith(previews: true);
        final notifications = await router.attach(
          'a',
          a,
          preferences: previous,
        );
        final failure = StateError('Native cleanup failed');
        desktop.configurationFailure = failure;
        await expectLater(
          notifications.preferences(enabled),
          throwsA(same(failure)),
        );
        expect(notifications.status.value.preferences.previews, isTrue);
        expect(saved, isEmpty);
        expect(saveAttempts, 0);
        expect(desktop.configurationAttempts.last['clearDelivered'], isTrue);

        desktop.configurationFailure = null;
        if (explicitRetry) {
          await notifications.preferences(previous);
        } else {
          await notifications.refresh();
        }
        final retry = desktop.configurationAttempts.last;
        expect((retry['preferences'] as Map)['previews'], isTrue);
        expect(retry['clearDelivered'], isTrue);
        expect(notifications.status.value.preferences.previews, isTrue);
        expect(saveAttempts, explicitRetry ? 1 : 0);

        final attempts = desktop.configurationAttempts.length;
        await notifications.refresh();
        expect(desktop.configurationAttempts, hasLength(attempts));
        incoming(aBackend, 'after-recovery');
        await tester.pump(const Duration(milliseconds: 400));
        expect(desktop.delivered.single['event'], 'after-recovery');
        expect(
          (desktop.delivered.single['preferences'] as Map)['previews'],
          isTrue,
        );
        await tester.pump(const Duration(milliseconds: 100));
      },
    );
  }

  testWidgets('late recovery failure cannot undo newer preferences', (
    tester,
  ) async {
    setUpFixture();
    final previous = enabled.copyWith(previews: true);
    final notifications = await router.attach('a', a, preferences: previous);
    desktop.configurationFailure = StateError('Initial cleanup failed');
    await expectLater(
      notifications.preferences(enabled),
      throwsA(same(desktop.configurationFailure)),
    );
    desktop.configurationFailure = null;
    final held = Completer<void>();
    desktop.configurationGate = held.future;
    final failure = StateError('Late repair failed');
    final recovering = expectLater(
      notifications.refresh(),
      throwsA(same(failure)),
    );
    await tester.pump();
    final attempts = desktop.configurationAttempts.length;
    await notifications.refresh();
    expect(desktop.configurationAttempts, hasLength(attempts));
    desktop.configurationGate = null;
    final next = enabled.copyWith(sound: false);
    await notifications.preferences(next);
    expect(desktop.configurationAttempts.last['clearDelivered'], isTrue);
    held.completeError(failure);
    await recovering;
    expect(notifications.status.value.preferences.toMap(), next.toMap());
    expect(saved['a']!.toMap(), next.toMap());
    final completedAttempts = desktop.configurationAttempts.length;
    await notifications.refresh();
    expect(desktop.configurationAttempts, hasLength(completedAttempts));
    await tester.pump(const Duration(milliseconds: 100));
  });

  test('only preview-enabled notifications identify their account', () async {
    setUpFixture();
    await router.registerAccounts({'a', 'b'});
    await router.attach(
      'a',
      a,
      preferences: const NotificationPreferences(enabled: true, previews: true),
    );
    await router.attach('b', b, preferences: enabled);
    incoming(aBackend, 'preview');
    incoming(bBackend, 'private');
    await Future<void>.delayed(const Duration(milliseconds: 400));
    final preview = desktop.delivered.singleWhere((v) => v['account'] == 'a');
    final private = desktop.delivered.singleWhere((v) => v['account'] == 'b');
    expect(preview['title'], contains('@a:test'));
    expect(private['title'], isNot(contains('@b:test')));
    expect((private['preferences'] as Map)['previews'], isFalse);
  });

  test(
    'privacy downgrade covers posts waiting on native configuration',
    () async {
      setUpFixture();
      await router.registerAccounts({'a'});
      await router.attach(
        'a',
        a,
        preferences: const NotificationPreferences(
          enabled: true,
          previews: true,
        ),
      );
      final held = Completer<void>();
      desktop.configurationGate = held.future;
      final saving = router.forAccount('a')!.preferences(enabled);
      expect(router.forAccount('a')!.status.value.preferences.previews, false);
      incoming(aBackend, 'during-privacy-change');
      await Future<void>.delayed(const Duration(milliseconds: 400));
      expect(
        (desktop.delivered.single['preferences'] as Map)['previews'],
        isFalse,
      );
      held.complete();
      await saving;
    },
  );

  test(
    'logout revokes native scope before a stalled stream finishes cancelling',
    () async {
      setUpFixture();
      final backend = SlowCancellationBackend();
      final controller = ChatController(backend);
      try {
        await router.registerAccounts({'slow', 'b'});
        await router.attach('slow', controller, preferences: enabled);
        await router.attach('b', b, preferences: enabled);
        final removing = router.remove('slow', logout: true);
        await Future<void>.delayed(Duration.zero);
        expect(desktop.calls.where((c) => c.$1 == 'accounts').last.$2!['ids'], [
          'b',
        ]);
        expect(
          desktop.calls
              .where((c) => c.$1 == 'clearAccount')
              .last
              .$2!['account'],
          'slow',
        );
        backend.cancellation.complete();
        await removing;
      } finally {
        if (!backend.cancellation.isCompleted) backend.cancellation.complete();
        await controller.dispose();
        await backend.notifications.close();
        await backend.incoming.close();
      }
    },
  );

  test(
    'OS suspension failures never prevent local quit quieting or cancellation',
    () async {
      setUpFixture();
      await attachBoth();
      desktop.failSuspension = true;
      incoming(aBackend, 'pending-a');
      incoming(bBackend, 'pending-b');
      await router.pauseForQuit();
      incoming(aBackend, 'during-quit');
      await Future<void>.delayed(const Duration(milliseconds: 400));
      expect(desktop.delivered, isEmpty);
      expect(router.forAccount('a')!.notice.value, isNotNull);
      await router.resumeAfterQuit();
      incoming(bBackend, 'after-cancel');
      await Future<void>.delayed(const Duration(milliseconds: 400));
      expect(desktop.delivered.single['event'], 'after-cancel');
    },
  );

  test(
    'one process suspension cancels all accounts and resumes both',
    () async {
      setUpFixture();
      await attachBoth();
      incoming(aBackend, 'before-a');
      incoming(bBackend, 'before-b');
      await router.pauseForQuit();
      await Future<void>.delayed(const Duration(milliseconds: 400));
      expect(desktop.delivered, isEmpty);
      expect(
        desktop.calls.where((c) => c.$1 == 'suspendNotifications').length,
        1,
      );
      await router.resumeAfterQuit();
      incoming(aBackend, 'after-a');
      incoming(bBackend, 'after-b');
      await Future<void>.delayed(const Duration(milliseconds: 400));
      expect(desktop.delivered.map((v) => v['account']), ['a', 'b']);
      expect(
        desktop.calls.where((c) => c.$1 == 'suspendNotifications').length,
        2,
      );
    },
  );

  testWidgets(
    'a delayed native suspension immediately quiets every account until cancelled quit resumes',
    (tester) async {
      setUpFixture();
      await attachBoth();
      final held = Completer<void>();
      desktop.suspensionGate = held.future;
      incoming(aBackend, 'queued-before-quit');
      final pausing = router.pauseForQuit();
      try {
        incoming(bBackend, 'arrived-during-suspension');
        await tester.pump(const Duration(milliseconds: 400));
        expect(desktop.delivered, isEmpty);
      } finally {
        held.complete();
        await pausing;
      }
      await router.resumeAfterQuit();
      incoming(aBackend, 'after-cancel-a');
      incoming(bBackend, 'after-cancel-b');
      await tester.pump(const Duration(milliseconds: 400));
      expect(desktop.delivered.map((value) => value['event']), [
        'after-cancel-a',
        'after-cancel-b',
      ]);
    },
  );
}
