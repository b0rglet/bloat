import 'dart:async';

import 'package:bloat/app/glass_widgets.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/room_features_backend.dart';
import 'package:bloat/core/room_list_filter.dart';
import 'package:bloat/features/rooms/member_safety_dialog.dart';
import 'package:bloat/features/rooms/room_discovery_dialog.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/room_backend.dart';
import 'support/generic_platform.dart';

const _member = RoomMemberActions(
  own: false,
  ignored: false,
  membership: 'join',
  powerLevel: '0',
  ownPowerLevel: '0',
  canKick: false,
  canBan: false,
  canUnban: false,
  canSetPower: false,
);

class _Backend extends RoomTestBackend
    implements RoomAdministrationBackend, RoomDiscoveryBackend {
  final ignored = <String>{};
  final reports = <String>[];
  final moderation = <RoomMemberAction>[];
  final searches = <(String, String?, String?)>[];
  final requests = <String, Completer<RoomDiscoveryPage>>{};
  Completer<RoomMemberActions>? memberRequest;
  RoomMemberActions member = _member;
  bool failReport = false;
  bool failIgnoredUsers = false;
  RoomDiscoveryPage initial = const RoomDiscoveryPage(rooms: []);

  @override
  Future<RoomMemberActions> memberActions(String roomId, String userId) async =>
      memberRequest?.future ??
      RoomMemberActions(
        own: false,
        ignored: ignored.contains(userId),
        membership: member.membership,
        powerLevel: member.powerLevel,
        ownPowerLevel: member.ownPowerLevel,
        canKick: member.canKick,
        canBan: member.canBan,
        canUnban: member.canUnban,
        canSetPower: member.canSetPower,
      );
  @override
  Future<void> moderateMember(
    String roomId,
    String userId,
    RoomMemberAction action, {
    String reason = '',
    int powerLevel = 0,
  }) async {
    moderation.add(action);
  }

  @override
  Future<void> setUserIgnored(String userId, bool value) async {
    value ? ignored.add(userId) : ignored.remove(userId);
  }

  @override
  Future<List<String>> ignoredUsers() async {
    if (failIgnoredUsers) {
      throw const ChatFailure(
        'Could not load ignored users. Check your connection, then refresh this list to try again. Your existing ignored users have not changed.',
      );
    }
    return ignored.toList();
  }

  @override
  Future<void> reportMessage(
    String roomId,
    String eventId,
    String reason,
  ) async {
    reports.add('$roomId|$eventId|$reason');
    if (failReport) throw const ChatFailure('Server rejected the report.');
  }

  @override
  Future<void> setRoomFavourite(String roomId, bool favourite) async {}
  @override
  Future<RoomDiscoveryPage> publicRooms(
    String query, {
    String? server,
    String? from,
  }) async {
    searches.add((query, server, from));
    return requests[query]?.future ?? initial;
  }

  @override
  Future<RoomDiscoveryPage> spaceHierarchy(
    String spaceId, {
    String? from,
  }) async => initial;
}

DiscoveredRoom _room(String name) => DiscoveredRoom(
  id: '!$name:test',
  name: name,
  alias: '#$name:test',
  topic: '',
  members: 5,
  joined: false,
  isSpace: false,
  joinRule: 'public',
  joinTarget: '#$name:test',
);

Future<void> _frame(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 250));
  await tester.pump();
}

Future<void> _open(
  WidgetTester tester,
  WidgetBuilder dialog, {
  Size size = const Size(1100, 900),
  double textScale = 1,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    BloatApplication(
      theme: bloatTheme(Brightness.dark),
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context)
            .copyWith(textScaler: TextScaler.linear(textScale)),
        child: child!,
      ),
      home: Builder(
        builder: (context) => BloatTextButton(
          onPressed: () =>
              showBloatDialog<void>(context: context, builder: dialog),
          child: const Text('Open test dialog'),
        ),
      ),
    ),
  );
  await tester.tap(find.text('Open test dialog'));
  await _frame(tester);
}

void main() {
  useGenericPlatform();
  for (final scale in [1.5, 2.0]) {
    genericTestWidgets(
      'room discovery remains usable at minimum window and text scale $scale',
      (tester) async {
        final backend = _Backend()
          ..initial = RoomDiscoveryPage(
            rooms: [_room('A room with a longer descriptive name')],
          );
        final controller = ChatController(backend);
        addTearDown(() async {
          await tester.pumpWidget(const SizedBox());
          await tester.runAsync(controller.dispose);
        });
        await _open(
          tester,
          (_) => RoomDiscoveryDialog(backend: backend, controller: controller),
          size: const Size(760, 560),
          textScale: scale,
        );
        expect(tester.takeException(), isNull);
        await tester.enterText(
          find.byKey(const ValueKey('directory-query')),
          'new query',
        );
        await tester.tap(find.text('Search'));
        await _frame(tester);
        expect(backend.searches.last.$1, 'new query');
        expect(find.text('Join').hitTestable(), findsOneWidget);
        final failed = backend.requests['new query'] = Completer();
        await tester.tap(find.text('Search'));
        await _frame(tester);
        failed.completeError(
          const ChatFailure(
            'Could not browse rooms. Check your connection and try again.',
          ),
        );
        await _frame(tester);
        expect(tester.takeException(), isNull);
        expect(
          find
              .text(
                'Could not browse rooms. Check your connection and try again.',
              )
              .hitTestable(),
          findsOneWidget,
        );
        expect(find.text('Refresh').hitTestable(), findsOneWidget);
        await tester.tap(find.text('Done'));
        await _frame(tester);
        expect(find.text('Discover public rooms'), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );
    genericTestWidgets(
      'Space directory remains usable at minimum window and text scale $scale',
      (tester) async {
        final backend = _Backend()
          ..initial = RoomDiscoveryPage(rooms: [_room('Space child room')]);
        final controller = ChatController(backend);
        addTearDown(() async {
          await tester.pumpWidget(const SizedBox());
          await tester.runAsync(controller.dispose);
        });
        await _open(
          tester,
          (_) => RoomDiscoveryDialog(
            backend: backend,
            controller: controller,
            spaceId: '!space:test',
            spaceName: 'A community Space with a descriptive name for its member rooms',
          ),
          size: const Size(760, 560),
          textScale: scale,
        );
        expect(tester.takeException(), isNull);
        expect(find.text('Join').hitTestable(), findsOneWidget);
        await tester.tap(find.text('Done'));
        await _frame(tester);
        expect(find.text('Space child room'), findsNothing);
      },
    );
    genericTestWidgets(
      'member moderation remains reachable at minimum window and text scale $scale',
      (tester) async {
        final backend = _Backend()
          ..member = const RoomMemberActions(
            own: false,
            ignored: false,
            membership: 'join',
            powerLevel: '0',
            ownPowerLevel: '100',
            canKick: true,
            canBan: true,
            canUnban: false,
            canSetPower: true,
          );
        await _open(
          tester,
          (_) => MemberSafetyDialog(
            backend: backend,
            roomId: '!room:test',
            userId: '@a-longer-user-name:example.org',
          ),
          size: const Size(760, 560),
          textScale: scale,
        );
        expect(tester.takeException(), isNull);
        await tester.ensureVisible(find.text('Ban…'));
        await tester.tap(find.text('Ban…'));
        await _frame(tester);
        expect(tester.takeException(), isNull);
        await tester.tap(find.text('Ban from room'));
        await _frame(tester);
        expect(backend.moderation, [RoomMemberAction.ban]);
        expect(tester.takeException(), isNull);
        await tester.tap(find.text('Done'));
        await _frame(tester);
        expect(find.text('Member actions'), findsNothing);
      },
    );
    genericTestWidgets(
      'report reason and submission remain reachable at minimum window and text scale $scale',
      (tester) async {
        final backend = _Backend()..failReport = true;
        await _open(
          tester,
          (_) => ReportMessageDialog(
            backend: backend,
            roomId: '!room:test',
            eventId: r'$event',
          ),
          size: const Size(760, 560),
          textScale: scale,
        );
        expect(tester.takeException(), isNull);
        await tester.ensureVisible(find.byKey(const ValueKey('report-reason')));
        await tester.enterText(
          find.byKey(const ValueKey('report-reason')),
          'Harassment',
        );
        await tester.tap(find.text('Send report'));
        await _frame(tester);
        expect(tester.takeException(), isNull);
        expect(backend.reports, [r'!room:test|$event|Harassment']);
        await tester.tap(find.text('Cancel'));
        await _frame(tester);
        expect(find.text('Report message'), findsNothing);
      },
    );
  }
  test('favourite promotion preserves backend order within each group', () {
    const rooms = [
      ChatRoom(id: '!recent:test', name: 'Zulu'),
      ChatRoom(id: '!first-favourite:test', name: 'Omega', favourite: true),
      ChatRoom(id: '!older:test', name: 'Alpha'),
      ChatRoom(id: '!second-favourite:test', name: 'Beta', favourite: true),
      ChatRoom(id: '!oldest:test', name: 'Delta'),
    ];
    expect(
      favouritesFirst(
        rooms,
        isFavourite: (room) => room.favourite,
      ).map((room) => room.id),
      [
        '!first-favourite:test',
        '!second-favourite:test',
        '!recent:test',
        '!older:test',
        '!oldest:test',
      ],
    );
    final ordinary = rooms.where((room) => !room.favourite);
    expect(
      favouritesFirst(ordinary, isFavourite: (room) => room.favourite),
      orderedEquals(ordinary),
    );
  });

  test('unread reminders and favourites are distinct filters', () {
    const reminder = ChatRoom(
      id: '!reminder:test',
      name: 'Reminder',
      markedUnread: true,
    );
    const mention = ChatRoom(
      id: '!mention:test',
      name: 'Mention',
      mentionCount: 1,
    );
    const favourite = ChatRoom(
      id: '!favourite:test',
      name: 'Favourite',
      favourite: true,
    );
    expect(RoomListFilter.unread.includes(reminder), isTrue);
    expect(RoomListFilter.unread.includes(mention), isTrue);
    expect(RoomListFilter.unread.includes(favourite), isFalse);
    expect(RoomListFilter.mentions.includes(reminder), isFalse);
    expect(RoomListFilter.favourites.includes(favourite), isTrue);
    expect(RoomListFilter.favourites.includes(reminder), isFalse);
    expect(RoomListFilter.mentions.includesInvitations, isFalse);
  });

  test('role grants do not exceed the acting moderator', () {
    const moderator = RoomMemberActions(
      own: false,
      ignored: false,
      membership: 'join',
      powerLevel: '0',
      ownPowerLevel: '50',
      canKick: true,
      canBan: true,
      canUnban: false,
      canSetPower: true,
    );
    expect(moderator.canGrant(50), isTrue);
    expect(moderator.canGrant(100), isFalse);
    expect(_member.canGrant(0), isFalse);
  });

  genericTestWidgets(
    'ordinary members can ignore without receiving moderation controls',
    (tester) async {
      final backend = _Backend();
      await _open(
        tester,
        (_) => MemberSafetyDialog(
          backend: backend,
          roomId: '!room:test',
          userId: '@peer:test',
        ),
      );
      expect(find.text('Ban…'), findsNothing);
      expect(find.text('Remove from room…'), findsNothing);
      expect(find.text('Joined · Member'), findsOneWidget);
      await tester.tap(find.text('Ignore user'));
      await _frame(tester);
      expect(backend.ignored, {'@peer:test'});
      expect(find.text('Stop ignoring user'), findsOneWidget);
      expect(backend.moderation, isEmpty);
      await tester.tap(find.text('Stop ignoring user'));
      await _frame(tester);
      expect(backend.ignored, isEmpty);
    },
  );

  genericTestWidgets('a failed report keeps the reason and can be retried', (
    tester,
  ) async {
    final backend = _Backend()..failReport = true;
    await _open(
      tester,
      (_) => ReportMessageDialog(
        backend: backend,
        roomId: '!room:test',
        eventId: r'$event',
      ),
    );
    await tester.enterText(
      find.byKey(const ValueKey('report-reason')),
      'Harassment',
    );
    await tester.tap(find.text('Send report'));
    await _frame(tester);
    expect(find.text('Server rejected the report.'), findsOneWidget);
    expect(
      tester
          .widget<BloatTextField>(find.byKey(const ValueKey('report-reason')))
          .controller!
          .text,
      'Harassment',
    );
    backend.failReport = false;
    await tester.tap(find.text('Send report'));
    await _frame(tester);
    expect(find.text('Report sent'), findsOneWidget);
    expect(backend.reports, [
      r'!room:test|$event|Harassment',
      r'!room:test|$event|Harassment',
    ]);
  });

  genericTestWidgets(
    'member actions can refresh changed moderation permissions',
    (tester) async {
      final backend = _Backend();
      await _open(
        tester,
        (_) => MemberSafetyDialog(
          backend: backend,
          roomId: '!room:test',
          userId: '@peer:test',
        ),
        size: const Size(760, 560),
        textScale: 2,
      );
      expect(find.text('Change role…'), findsNothing);
      backend.member = const RoomMemberActions(
        own: false,
        ignored: false,
        membership: 'invite',
        powerLevel: '0',
        ownPowerLevel: '100',
        canKick: true,
        canBan: true,
        canUnban: false,
        canSetPower: true,
      );
      await tester.tap(find.text('Refresh'));
      await _frame(tester);
      expect(find.text('Invited · Member'), findsOneWidget);
      await tester.ensureVisible(find.text('Change role…'));
      await tester.tap(find.text('Change role…'));
      await _frame(tester);
      await tester.tap(find.text('Administrator (100)'));
      await _frame(tester);
      expect(
        find.textContaining('You may not be able to undo this promotion'),
        findsOneWidget,
      );
      await tester.tap(find.text('Cancel'));
      await _frame(tester);
      expect(backend.moderation, isEmpty);
      expect(find.text('Member actions'), findsOneWidget);
      backend.memberRequest = Completer();
      await tester.tap(find.text('Refresh'));
      await tester.pump();
      backend.memberRequest!.completeError(
        const ChatFailure('Permissions unavailable.'),
      );
      await _frame(tester);
      expect(find.text('Permissions unavailable.'), findsOneWidget);
      expect(find.text('Ban…'), findsNothing);
      expect(find.text('Change role…'), findsNothing);
      backend.memberRequest = null;
      await tester.tap(find.text('Retry'));
      await _frame(tester);
      expect(find.text('Ban…'), findsOneWidget);
    },
  );

  genericTestWidgets('closing a member dialog does not wait for its request', (
    tester,
  ) async {
    final backend = _Backend()..memberRequest = Completer();
    await _open(
      tester,
      (_) => MemberSafetyDialog(
        backend: backend,
        roomId: '!room:test',
        userId: '@peer:test',
      ),
    );
    await tester.tap(find.text('Done'));
    await _frame(tester);
    expect(find.text('Member actions'), findsNothing);
    backend.memberRequest!.complete(_member);
    await _frame(tester);
    expect(tester.takeException(), isNull);
  });

  genericTestWidgets(
    'directory browsing does not join and rejects stale search replies',
    (tester) async {
      final backend = _Backend()
        ..initial = RoomDiscoveryPage(rooms: [_room('Initial')]);
      final controller = ChatController(backend);
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox());
        await tester.runAsync(controller.dispose);
      });
      await _open(
        tester,
        (_) => RoomDiscoveryDialog(backend: backend, controller: controller),
      );
      expect(find.text('Initial'), findsOneWidget);
      expect(backend.actions, isEmpty);
      backend.requests['old'] = Completer();
      backend.requests['new'] = Completer();
      await tester.enterText(
        find.byKey(const ValueKey('directory-query')),
        'old',
      );
      await tester.tap(find.text('Search'));
      await _frame(tester);
      await tester.enterText(
        find.byKey(const ValueKey('directory-query')),
        'new',
      );
      await tester.tap(find.text('Search'));
      await _frame(tester);
      backend.requests['new']!.complete(
        RoomDiscoveryPage(rooms: [_room('Newest')]),
      );
      await _frame(tester);
      backend.requests['old']!.complete(
        RoomDiscoveryPage(rooms: [_room('Stale')]),
      );
      await _frame(tester);
      expect(find.text('Newest'), findsOneWidget);
      expect(find.text('Stale'), findsNothing);
      expect(backend.actions, isEmpty);
      expect(backend.searches.map((entry) => entry.$1), ['', 'old', 'new']);
    },
  );

  genericTestWidgets(
    'ignored users can be restored without finding an old message',
    (tester) async {
      final backend = _Backend()..ignored.add('@hidden:test');
      await _open(tester, (_) => IgnoredUsersDialog(backend: backend));
      await tester.tap(find.text('Stop ignoring'));
      await _frame(tester);
      expect(backend.ignored, isEmpty);
      expect(
        find.text('No users are ignored by this account.'),
        findsOneWidget,
      );
    },
  );

  genericTestWidgets(
    'directory retry keeps the failed page and submitted search',
    (tester) async {
      final backend = _Backend()
        ..initial = RoomDiscoveryPage(
          rooms: [_room('First page')],
          nextBatch: 'page-2',
        );
      final controller = ChatController(backend);
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox());
        await tester.runAsync(controller.dispose);
      });
      await _open(
        tester,
        (_) => RoomDiscoveryDialog(backend: backend, controller: controller),
      );
      final failure = backend.requests[''] = Completer();
      await tester.tap(find.text('Next'));
      await _frame(tester);
      failure.completeError(const ChatFailure('The directory is offline.'));
      await _frame(tester);
      expect(find.text('First page'), findsOneWidget);
      expect(find.text('Page 1'), findsOneWidget);
      // Editing an unsubmitted query must not change what Retry retries.
      await tester.enterText(
        find.byKey(const ValueKey('directory-query')),
        'draft search',
      );
      backend.requests.remove('');
      backend.initial = RoomDiscoveryPage(rooms: [_room('Second page')]);
      await tester.tap(find.text('Try again'));
      await _frame(tester);
      expect(backend.searches.last, ('', null, 'page-2'));
      expect(find.text('Second page'), findsOneWidget);
      expect(find.text('Page 2'), findsOneWidget);
      expect(find.text('5 members · Public'), findsOneWidget);
      backend.initial = RoomDiscoveryPage(
        rooms: [_room('First page')],
        nextBatch: 'page-2',
      );
      await tester.tap(find.text('Previous'));
      await _frame(tester);
      expect(backend.searches.last, ('', null, null));
      expect(find.text('First page'), findsOneWidget);
      expect(find.text('Page 1'), findsOneWidget);
    },
  );

  genericTestWidgets(
    'ignored user failures remain scrollable at large text sizes',
    (tester) async {
      final backend = _Backend()..failIgnoredUsers = true;
      await _open(
        tester,
        (_) => IgnoredUsersDialog(backend: backend),
        size: const Size(760, 560),
        textScale: 2,
      );
      expect(tester.takeException(), isNull);
      expect(find.text('Refresh').hitTestable(), findsOneWidget);
      backend.failIgnoredUsers = false;
      backend.ignored.add(
        '@a-person-with-a-long-name:a-long-homeserver.example',
      );
      await tester.tap(find.text('Refresh'));
      await _frame(tester);
      expect(tester.takeException(), isNull);
      await tester.tap(find.text('Stop ignoring'));
      await _frame(tester);
      expect(backend.ignored, isEmpty);
      await tester.tap(find.text('Done'));
      await _frame(tester);
      expect(tester.takeException(), isNull);
    },
  );
}
