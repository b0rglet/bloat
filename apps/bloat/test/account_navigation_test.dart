import 'dart:async';

import 'package:bloat/core/account_navigation.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/models.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/multi_account_backend.dart';

void main() {
  late MultiAccountBackend a, b;
  late ChatController first, second;
  late AccountNavigation navigation;
  setUp(() async {
    a = MultiAccountBackend('@alice:a.test');
    b = MultiAccountBackend('@alice:b.test');
    first = ChatController(a)..start();
    second = ChatController(b)..start();
    await Future<void>.delayed(Duration.zero);
    navigation = AccountNavigation()
      ..updateAccounts([
        AccountView(id: 'a', userId: a.userId, controller: first),
        AccountView(id: 'b', userId: b.userId, controller: second),
      ]);
  });
  tearDown(() async {
    navigation.dispose();
    await Future.wait([first.dispose(), second.dispose()]);
  });

  test(
    'a failed restore suspends its Space filter until the account recovers',
    () async {
      final selected = (accountId: 'b', spaceId: sharedSpace.id);
      navigation.selectSpace(selected);
      final active = AccountView(id: 'a', userId: a.userId, controller: first);
      navigation.updateAccounts([
        active,
        AccountView(id: 'b', userId: b.userId, restoring: true),
      ]);
      expect(navigation.selectedSpace, selected);
      navigation.updateAccounts([
        active,
        AccountView(id: 'b', userId: b.userId, error: 'Restore failed'),
      ]);
      expect(navigation.selectedSpace, isNull);
      expect(navigation.preferredSpace, selected);
      expect(
        navigation.visibleRooms.any((entry) => entry.account.id == 'a'),
        isTrue,
      );
      // Opening another account's room while the filter is suspended keeps it.
      final room = navigation.visibleRooms.firstWhere(
        (entry) => entry.account.id == 'a' && !entry.room.isSpace,
      );
      await navigation.openRoom((accountId: 'a', roomId: room.room.id));
      expect(navigation.preferredSpace, selected);
      navigation.updateAccounts([
        active,
        AccountView(id: 'b', userId: b.userId, controller: second),
      ]);
      expect(navigation.selectedSpace, selected);
      expect(navigation.visibleRooms.single.account.id, 'b');
    },
  );

  test('shared rooms and Spaces remain account-qualified and metadata cannot move the filter', () async {
    expect(navigation.allRooms.map((entry) => entry.ref), [
      (accountId: 'a', roomId: sharedRoom.id),
      (accountId: 'b', roomId: sharedRoom.id),
    ]);
    await navigation.openRoom((accountId: 'a', roomId: sharedRoom.id));
    first.saveDraft(sharedRoom.id, 'Draft A');
    second.saveDraft(sharedRoom.id, 'Draft B');
    navigation.selectSpace((accountId: 'b', spaceId: sharedSpace.id));
    expect(navigation.visibleRooms.single.account.id, 'b');
    expect(navigation.activeAccountId, 'a');
    a.publish(
      rooms: [
        const ChatRoom(id: '!shared:test', name: 'Updated name'),
        sharedSpace,
      ],
    );
    expect(navigation.selectedSpace, (accountId: 'b', spaceId: sharedSpace.id));
    navigation.setGrouped(false);
    expect(navigation.visibleRooms.single.account.id, 'b');
    await navigation.openRoom((accountId: 'b', roomId: sharedRoom.id));
    expect(navigation.selectedSpace, (accountId: 'b', spaceId: sharedSpace.id));
    await navigation.openRoom((accountId: 'a', roomId: sharedRoom.id));
    expect(navigation.selectedSpace, isNull);
    expect(first.draftFor(sharedRoom.id), 'Draft A');
    expect(second.draftFor(sharedRoom.id), 'Draft B');
  });

  test('a stalled account open does not delay another account or reclaim navigation', () async {
    a.closeGates[0] = Completer<void>();
    final opening = navigation.openRoom((
      accountId: 'a',
      roomId: sharedRoom.id,
    ));
    await navigation.openRoom((accountId: 'b', roomId: sharedRoom.id));
    expect(navigation.activeAccountId, 'b');
    expect(second.selection.value!.id, sharedRoom.id);
    a.closeGates[0]!.complete();
    await opening;
    expect(navigation.activeAccountId, 'b');
    expect(first.acceptingSends, isTrue);
    expect(second.acceptingSends, isTrue);
  });

  test('timeline-only changes do not rebuild shared room projection', () {
    var changes = 0;
    navigation.addListener(() => changes++);
    final rooms = navigation.allRooms;
    first.timeline.value = first.timeline.value.copyWith(loading: true);
    second.timeline.value = second.timeline.value.copyWith(loading: true);
    expect(changes, 0);
    expect(identical(navigation.allRooms, rooms), isTrue);
    navigation.updateAccounts([navigation.accounts.first]);
    expect(navigation.multiple, isFalse);
    expect(navigation.allRooms.single.account.id, 'a');
    b.publish();
    expect(navigation.allRooms.single.account.id, 'a');
  });
}
