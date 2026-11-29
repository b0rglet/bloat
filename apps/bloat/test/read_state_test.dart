import 'package:flutter_test/flutter_test.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/read_state.dart';

// Deliberately opposite lexical/timestamp order: only timeline order is valid.
const ids = [r'$z', r'$y', r'$b', r'$a'];
ChatRoom room({
  String? latest,
  String? read = r'$z',
  String? fully = r'$z',
  int unread = 3,
  bool reminder = false,
}) => ChatRoom(
  id: '!room:test',
  name: 'Room',
  unreadCount: unread,
  notificationCount: unread,
  mentionCount: 1,
  latestEventId: latest ?? ids.last,
  readEventId: read,
  fullyReadEventId: fully,
  markedUnread: reminder,
);
ChatMessage message(
  String id, {
  MessageKind kind = MessageKind.text,
  bool highlighted = false,
}) => ChatMessage(
  id: id,
  eventId: id,
  senderId: '@other:test',
  senderName: 'Other',
  body: id,
  timestamp: DateTime(2030).subtract(Duration(days: ids.indexOf(id) + 1)),
  kind: kind,
  highlighted: highlighted,
);
void window(
  ReadTracker tracker,
  ChatRoom value, {
  List<String> events = ids,
  bool start = true,
}) {
  tracker.roomUpdate(value);
  tracker.timelineUpdate(
    TimelineState(
      room: value,
      messages: events
          .map((id) => message(id, highlighted: id == r'$b'))
          .toList(),
      readEventId: value.readEventId,
      fullyReadEventId: value.fullyReadEventId,
      readStartKnown: start,
    ),
  );
}

void viewed(ReadTracker tracker, String id) =>
    tracker.recordVisible('!room:test', MessageVisibility(id, 0, 1, 1));

void main() {
  late ReadTracker tracker;
  setUp(() => tracker = ReadTracker({}));
  tearDown(() => tracker.dispose());

  test('mark read clears an unopened room and ignores a stale live window', () {
    final original = room(reminder: true);
    window(tracker, original, events: ids.take(2).toList());
    tracker.markRead(original);
    expect(tracker.project(original).unreadCount, 0);
    expect(tracker.project(original).markedUnread, isFalse);
    expect(tracker.forRoom(original.id)!.fullyRead, ids.last);
    expect(tracker.forRoom(original.id)!.reminderPending, isTrue);
    expect(tracker.forRoom(original.id)!.pending, isTrue);
    window(tracker, original, events: ids.take(2).toList());
    expect(tracker.project(original).mentionCount, 0);
    final next = room(latest: r'$next', unread: 1);
    window(tracker, next, events: [...ids, r'$next']);
    expect(tracker.firstUnread(next.id), r'$next');
    expect(tracker.project(next).unreadCount, 1);
  });

  test('an empty room can clear its reminder without sending a receipt', () {
    const empty = ChatRoom(
      id: '!empty:test',
      name: 'Empty',
      markedUnread: true,
    );
    tracker.markRead(empty);
    expect(tracker.project(empty).markedUnread, isFalse);
    expect(tracker.forRoom(empty.id)!.reminderPending, isTrue);
    expect(tracker.forRoom(empty.id)!.pending, isFalse);
  });

  test('viewed progress clears counts immediately and stale SDK counts cannot restore them', () {
    final raw = room();
    window(tracker, raw);
    viewed(tracker, r'$y');
    expect(tracker.project(raw).unreadCount, 2);
    expect(tracker.firstUnread(raw.id), r'$b');
    viewed(tracker, r'$b');
    viewed(tracker, r'$a');
    expect(tracker.forRoom(raw.id)!.fullyRead, r'$a');
    tracker.roomUpdate(raw);
    expect(tracker.project(raw).unreadCount, 0);
    expect(tracker.project(raw).notificationCount, 0);
    expect(tracker.project(raw).mentionCount, 0);
    expect(tracker.firstUnread(raw.id), isNull);
    expect(tracker.forRoom(raw.id)!.pending, isTrue);
  });

  test('reading above the live end leaves newer messages unread', () {
    final raw = room();
    window(tracker, raw);
    viewed(tracker, r'$y');
    expect(tracker.forRoom(raw.id)!.seen, r'$y');
    expect(tracker.forRoom(raw.id)!.fullyRead, r'$y');
    expect(tracker.project(raw).unreadCount, 2);
  });

  test(
    'an SDK marker before the first displayed message anchors contiguous reads',
    () {
      final raw = room(read: r'$hidden-member', fully: r'$hidden-member');
      window(tracker, raw, events: ids.skip(1).toList());
      viewed(tracker, r'$y');
      expect(tracker.forRoom(raw.id)!.fullyRead, r'$y');
      expect(tracker.project(raw).unreadCount, 2);
    },
  );

  test('seen receipts cross a gap without advancing fully read or erasing unseen messages', () {
    final raw = room();
    window(tracker, raw);
    viewed(tracker, r'$a');
    expect(tracker.forRoom(raw.id)!.seen, r'$a');
    expect(tracker.forRoom(raw.id)!.fullyRead, r'$z');
    final echo = room(read: r'$a', unread: 0);
    tracker.roomUpdate(echo);
    expect(tracker.project(echo).unreadCount, 2);
    expect(tracker.firstUnread(raw.id), r'$y');
    viewed(tracker, r'$y');
    viewed(tracker, r'$b');
    expect(tracker.forRoom(raw.id)!.fullyRead, r'$a');
    expect(tracker.project(echo).unreadCount, 0);
  });

  test('a fresh device preserves another device’s gap and follows its fully-read advance', () {
    final gap = room(read: r'$a', unread: 0);
    window(tracker, gap);
    expect(tracker.project(gap).unreadCount, 2);
    expect(tracker.firstUnread(gap.id), r'$y');
    final read = room(read: r'$a', fully: r'$a', unread: 0);
    tracker.roomUpdate(read);
    expect(tracker.project(read).unreadCount, 0);
    expect(tracker.firstUnread(read.id), isNull);
  });

  test('new arrivals remain unread while the previously viewed batch is awaiting sync', () {
    final raw = room();
    window(tracker, raw);
    for (final id in ids.skip(1)) {
      viewed(tracker, id);
    }
    const fresh = r'$0-new';
    final incoming = room(latest: fresh, unread: 4);
    tracker.roomUpdate(incoming);
    expect(tracker.project(incoming).unreadCount, 1);
    window(tracker, incoming, events: [...ids, fresh]);
    expect(tracker.project(incoming).unreadCount, 1);
    expect(tracker.firstUnread(incoming.id), fresh);
  });

  for (final delayedReceipt in [false, true]) {
    test(
      'a fresh restored room respects its seen receipt, delayed = $delayedReceipt',
      () {
        final history = List.generate(35, (i) => 'recovered-$i');
        final raw = room(
          latest: history.last,
          read: history[24],
          fully: null,
          unread: 10,
        );
        final initial = delayedReceipt
            ? room(latest: history.last, read: null, fully: null, unread: 10)
            : raw;
        tracker.roomUpdate(initial);
        tracker.timelineUpdate(
          TimelineState(
            room: initial,
            messages: history.map((id) => message(id)).toList(),
            readEventId: initial.readEventId,
            fullyReadEventId: 'room-create',
            readStartKnown: true,
          ),
        );
        if (delayedReceipt) tracker.roomUpdate(raw);
        expect(tracker.project(raw).unreadCount, 10);
        for (final id in history.skip(25)) {
          viewed(tracker, id);
        }
        expect(tracker.project(raw).unreadCount, 0);
        expect(tracker.forRoom(raw.id)?.fullyRead, history.last);
      },
    );
  }

  test('a new SDK count can arrive before the room preview changes', () {
    final old = room(read: ids.last, fully: ids.last, unread: 0);
    window(tracker, old);
    final incoming = room(read: ids.last, fully: ids.last, unread: 2);
    tracker.roomUpdate(incoming);
    expect(tracker.project(incoming).unreadCount, 2);
    expect(tracker.project(incoming).notificationCount, 2);
    // A duplicate snapshot cannot consume the delta.
    window(tracker, incoming);
    expect(tracker.project(incoming).unreadCount, 2);
    tracker.roomUpdate(old);
    expect(tracker.project(old).unreadCount, 0);
  });

  // F204. The SDK raises the count and moves the room's latest event in two
  // separate updates, and a summary can be published between them. A new
  // message counted before the preview moved must not also be booked as older
  // than the window, or it is counted twice once it reaches the timeline.
  for (final previewFirst in [false, true]) {
    test(
      'a count published before the preview moves never counts a message '
      'twice (${previewFirst ? 'preview, then timeline' : 'timeline, then preview'})',
      () {
        ChatRoom summary(int unread, String latest) => ChatRoom(
          id: '!room:test',
          name: 'Room',
          unreadCount: unread,
          notificationCount: unread,
          latestEventId: latest,
        );
        void show(
          ChatRoom value,
          List<String> events,
        ) => tracker.timelineUpdate(
          TimelineState(
            room: value,
            messages: events.map(message).toList(),
            // The native timeline seeds room creation when nothing was read.
            fullyReadEventId: r'$create',
          ),
        );
        final opened = summary(1, r'$z');
        tracker.roomUpdate(opened);
        show(opened, [r'$z']);
        expect(tracker.project(opened).unreadCount, 1);
        final counted = summary(2, r'$z');
        tracker.roomUpdate(counted);
        expect(tracker.project(counted).unreadCount, 2);
        final caughtUp = summary(2, r'$y');
        if (previewFirst) {
          tracker.roomUpdate(caughtUp);
          show(caughtUp, [r'$z', r'$y']);
        } else {
          show(counted, [r'$z', r'$y']);
          tracker.roomUpdate(caughtUp);
        }
        expect(tracker.project(caughtUp).unreadCount, 2);
        viewed(tracker, r'$z');
        viewed(tracker, r'$y');
        expect(tracker.project(caughtUp).unreadCount, 0);
      },
    );
  }

  test('a timeline ahead of the room preview never counts a message twice', () {
    ChatRoom summary(int unread) => ChatRoom(
      id: '!room:test',
      name: 'Room',
      unreadCount: unread,
      notificationCount: unread,
      latestEventId: r'$z',
    );
    void show(List<String> events) => tracker.timelineUpdate(
      TimelineState(
        room: summary(2),
        messages: events.map(message).toList(),
        fullyReadEventId: r'$create',
      ),
    );
    tracker.roomUpdate(summary(1));
    show([r'$z']);
    tracker.roomUpdate(summary(2));
    // The preview never moves to $y, but the timeline shows it after $z.
    show([r'$z', r'$y']);
    expect(tracker.project(summary(2)).unreadCount, 2);
    expect(tracker.forRoom('!room:test')!.olderUnread, 0);
    // Reading both sends a receipt; the SDK count then follows.
    viewed(tracker, r'$z');
    viewed(tracker, r'$y');
    tracker.roomUpdate(summary(0));
    expect(tracker.project(summary(0)).unreadCount, 0);
  });

  test(
    'a count that arrives after the timeline moved ahead keeps its range',
    () {
      ChatRoom summary(int unread) => ChatRoom(
        id: '!room:test',
        name: 'Room',
        unreadCount: unread,
        notificationCount: unread,
        latestEventId: r'$z',
      );
      void show(List<String> events) => tracker.timelineUpdate(
        TimelineState(
          room: summary(1),
          messages: events.map(message).toList(),
          fullyReadEventId: r'$create',
        ),
      );
      tracker.roomUpdate(summary(1));
      show([r'$z']);
      // $y reaches the timeline before the summary counts it, and the summary's
      // latest event stays at $z.
      show([r'$z', r'$y']);
      tracker.roomUpdate(summary(2));
      expect(tracker.project(summary(2)).unreadCount, 2);
      expect(tracker.forRoom('!room:test')!.unreadFrom, r'$z');
      expect(tracker.forRoom('!room:test')!.olderUnread, 0);
      viewed(tracker, r'$z');
      expect(tracker.project(summary(2)).unreadCount, 1);
      viewed(tracker, r'$y');
      expect(tracker.project(summary(2)).unreadCount, 0);
    },
  );

  test(
    'a coalesced SDK receipt and arrival cannot hide a closed room badge',
    () {
      final old = room();
      window(tracker, old);
      for (final id in ids.skip(1)) {
        viewed(tracker, id);
      }
      final incoming = room(latest: 'new', unread: 1);
      tracker.roomUpdate(incoming);
      expect(tracker.project(incoming).unreadCount, 1);
      window(tracker, incoming, events: [...ids, 'new']);
      expect(tracker.firstUnread(old.id), 'new');
      viewed(tracker, 'new');
      expect(tracker.project(incoming).unreadCount, 0);
    },
  );

  test('an unknown latest event cannot make a cached window authoritative', () {
    ChatRoom summary(int unread) => ChatRoom(
      id: '!room:test',
      name: 'Room',
      readEventId: ids.first,
      fullyReadEventId: ids.first,
      unreadCount: unread,
      notificationCount: unread,
    );
    window(tracker, summary(3));
    for (final id in ids.skip(1)) {
      viewed(tracker, id);
    }
    tracker.roomUpdate(summary(0));
    tracker.roomUpdate(summary(1));
    expect(tracker.project(summary(1)).unreadCount, 1);
    expect(tracker.project(summary(1)).notificationCount, 1);
    window(tracker, summary(1), events: [...ids, 'new']);
    expect(tracker.firstUnread('!room:test'), 'new');
    viewed(tracker, 'new');
    expect(tracker.project(summary(1)).unreadCount, 0);
  });

  test('losing the room preview cannot reinstate the count at mark-read', () {
    final old = room(unread: 350);
    window(tracker, old);
    tracker.markRead(old);
    final hidden = ChatRoom(
      id: old.id,
      name: old.name,
      readEventId: old.readEventId,
      fullyReadEventId: old.fullyReadEventId,
      unreadCount: 350,
    );
    tracker.roomUpdate(hidden);
    expect(tracker.project(hidden).unreadCount, 0);
    final incoming = hidden.withReadCounts(
      unread: 351,
      notifications: 1,
      mentions: 0,
      reminder: false,
    );
    tracker.roomUpdate(incoming);
    expect(tracker.project(incoming).unreadCount, 1);
  });

  test(
    'a restored clear without a current preview cannot hide offline arrivals',
    () {
      final restored = ReadTracker({
        '!room:test': RoomReadProgress(
          seen: ids.last,
          fullyRead: ids.last,
          clearedLatest: ids.last,
        ),
      });
      addTearDown(restored.dispose);
      final fresh = ChatRoom(
        id: '!room:test',
        name: 'Room',
        readEventId: ids.first,
        fullyReadEventId: ids.first,
        unreadCount: 5,
      );
      restored.roomUpdate(fresh);
      expect(restored.project(fresh).unreadCount, 5);
    },
  );

  test('partial/tall messages require contiguous viewed coverage and reset on reflow', () {
    window(tracker, room());
    expect(
      tracker.recordVisible(
        '!room:test',
        const MessageVisibility(r'$y', .5, 1, 1),
      ),
      isFalse,
    );
    expect(tracker.locallyViewed('!room:test', r'$y'), isFalse);
    // Resizing cannot combine fragments from a previous layout.
    expect(
      tracker.recordVisible(
        '!room:test',
        const MessageVisibility(r'$y', 0, .5, 2),
      ),
      isFalse,
    );
    expect(
      tracker.recordVisible(
        '!room:test',
        const MessageVisibility(r'$y', .5, 1, 2),
      ),
      isTrue,
    );
    expect(tracker.locallyViewed('!room:test', r'$y'), isTrue);
  });

  test('undecryptable placeholders never count as read content', () {
    final raw = room();
    tracker.roomUpdate(raw);
    tracker.timelineUpdate(
      TimelineState(
        room: raw,
        readStartKnown: true,
        readEventId: r'$z',
        fullyReadEventId: r'$z',
        messages: [
          message(r'$z'),
          message(r'$y', kind: MessageKind.missingKeys),
        ],
      ),
    );
    expect(
      tracker.recordVisible(raw.id, const MessageVisibility(r'$y', 0, 1, 1)),
      isFalse,
    );
    expect(tracker.locallyViewed(raw.id, r'$y'), isFalse);
  });

  test('offline sparse progress survives serialization and delayed acknowledgements', () {
    final raw = room();
    window(tracker, raw);
    viewed(tracker, r'$a');
    final submitted = tracker.forRoom(raw.id)!;
    viewed(tracker, r'$y');
    tracker.acknowledge(raw.id, submitted);
    expect(tracker.forRoom(raw.id)!.pending, isTrue);
    final restored = ReadTracker(
      tracker.progress.map(
        (key, value) =>
            MapEntry(key, RoomReadProgress.fromJson(value.toJson())),
      ),
    );
    addTearDown(restored.dispose);
    window(restored, raw);
    expect(restored.project(raw).unreadCount, 1);
    expect(restored.firstUnread(raw.id), r'$b');
    expect(restored.forRoom(raw.id)!.pending, isTrue);
  });

  test('unknown history is retained rather than cleared by viewing the loaded tail', () {
    final raw = room(read: r'$outside', fully: r'$outside', unread: 40);
    window(tracker, raw, start: false);
    for (final id in ids) {
      viewed(tracker, id);
    }
    expect(tracker.forRoom(raw.id)!.fullyRead, r'$outside');
    expect(tracker.project(raw).unreadCount, 36);
  });

  test('paging through read history cannot recreate a badge', () {
    final events = List.generate(401, (i) => 'event-$i');
    final raw = room(
      latest: events.last,
      read: 'hidden',
      fully: 'hidden',
      unread: 0,
    );
    window(tracker, raw, events: events, start: false);
    expect(tracker.project(raw).unreadCount, 0);
    expect(tracker.firstUnread(raw.id), isNull);
    for (final size in [2, 401, 0, 401]) {
      window(
        tracker,
        raw,
        events: events.skip(events.length - size).toList(),
        start: false,
      );
      expect(tracker.project(raw).unreadCount, 0);
      expect(tracker.forRoom(raw.id)!.olderUnread, 0);
    }
  });

  test('reading old cached messages does not consume newer SDK unreads', () {
    final events = List.generate(401, (i) => 'event-$i');
    final raw = room(
      latest: events.last,
      read: 'hidden',
      fully: 'hidden',
      unread: 2,
    );
    window(tracker, raw, events: events, start: false);
    expect(tracker.project(raw).unreadCount, 2);
    viewed(tracker, events.first);
    expect(tracker.project(raw).unreadCount, 2);
    viewed(tracker, events.last);
    expect(tracker.project(raw).unreadCount, 1);
    window(tracker, raw, events: events.sublist(399), start: false);
    expect(tracker.project(raw).unreadCount, 1);
  });

  test(
    'mark unread remains a reminder without fabricating unread messages',
    () {
      final raw = room(read: r'$a', fully: r'$a', unread: 0);
      window(tracker, raw);
      tracker.remind(raw.id);
      expect(tracker.project(raw).markedUnread, isTrue);
      expect(tracker.project(raw).unreadCount, 0);
      tracker.clearReminderWhenViewed(raw.id);
      expect(tracker.project(raw).markedUnread, isFalse);
      expect(tracker.forRoom(raw.id)!.reminderPending, isTrue);
      tracker.acknowledge(raw.id, tracker.forRoom(raw.id)!);
      tracker.roomUpdate(raw); // Echo releases the local override.
      final remoteReminder = room(
        read: r'$a',
        fully: r'$a',
        unread: 0,
        reminder: true,
      );
      tracker.roomUpdate(remoteReminder);
      expect(tracker.project(remoteReminder).markedUnread, isTrue);
    },
  );
  test(
    'another device private position is never queued for public sharing',
    () {
      final raw = room();
      window(tracker, raw);
      final remote = room(read: r'$a', fully: r'$a', unread: 0);
      tracker.roomUpdate(remote);
      tracker.sharePreferenceChanged();
      expect(tracker.forRoom(raw.id)!.seen, isNull);
      expect(tracker.forRoom(raw.id)!.pending, isFalse);
      viewed(tracker, r'$y');
      expect(tracker.forRoom(raw.id)!.seen, r'$y');
      expect(tracker.forRoom(raw.id)!.pending, isTrue);
    },
  );
  test('viewing continues when an offline pending position leaves the bounded tail', () {
    final raw = room();
    window(tracker, raw);
    viewed(tracker, r'$y');
    expect(tracker.forRoom(raw.id)!.pending, isTrue);
    const next = r'$next';
    final incoming = room(latest: next, unread: 4);
    window(tracker, incoming, events: [r'$b', r'$a', next], start: false);
    viewed(tracker, next);
    expect(tracker.forRoom(raw.id)!.seen, next);
    expect(tracker.forRoom(raw.id)!.pending, isTrue);
    expect(tracker.firstUnread(raw.id), r'$b');
  });

  test(
    'a saved older count from before range tracking is rebuilt from the SDK',
    () {
      final raw = room(read: 'hidden', fully: 'hidden', unread: 0);
      final restored = ReadTracker({
        raw.id: RoomReadProgress.fromJson({
          ...const RoomReadProgress(
            seen: 'pending',
            fullyRead: 'hidden',
            olderUnread: 380,
            pending: true,
            reminder: true,
            reminderPending: true,
          ).toJson(),
        }),
      });
      addTearDown(restored.dispose);
      window(restored, raw, start: false);
      expect(restored.project(raw).unreadCount, 0);
      final saved = restored.forRoom(raw.id)!;
      expect(saved.seen, 'pending');
      expect(saved.pending, isTrue);
      expect(saved.reminderPending, isTrue);
    },
  );

  test(
    'a newer fully-read marker outside the timeline releases older gaps',
    () {
      final original = room(read: 'before', fully: 'before', unread: 40);
      window(tracker, original, start: false);
      viewed(tracker, ids.last);
      expect(tracker.project(original).unreadCount, 39);
      final advanced = room(read: 'after', fully: 'after', unread: 0);
      tracker.roomUpdate(advanced);
      expect(tracker.project(advanced).unreadCount, 0);
      expect(tracker.firstUnread(advanced.id), isNull);
    },
  );

  test(
    'a remote full read through a hidden latest event clears the old window',
    () {
      final original = room();
      window(tracker, original);
      final cleared = room(
        latest: 'hidden',
        read: 'hidden',
        fully: 'hidden',
        unread: 3,
      );
      tracker.roomUpdate(cleared);
      expect(tracker.project(cleared).unreadCount, 0);
      expect(tracker.firstUnread(cleared.id), isNull);
      expect(tracker.forRoom(cleared.id)!.pending, isFalse);
    },
  );

  test('a stale snapshot missing the live end cannot allocate SDK unreads to old rows', () {
    final raw = room(read: 'hidden', fully: 'hidden', unread: 2);
    window(tracker, raw, events: ids.take(2).toList(), start: false);
    viewed(tracker, ids.first);
    expect(tracker.project(raw).unreadCount, 2);
    window(tracker, raw, start: false);
    expect(tracker.project(raw).unreadCount, 2);
    expect(tracker.firstUnread(raw.id), ids[2]);
  });

  test('an SDK count correction replaces a provisional unplaced estimate', () {
    final original = room(read: 'hidden', fully: 'hidden', unread: 30);
    window(tracker, original, start: false);
    final corrected = room(read: 'hidden', fully: 'hidden', unread: 0);
    tracker.roomUpdate(corrected);
    expect(tracker.project(corrected).unreadCount, 0);
    expect(tracker.firstUnread(original.id), isNull);
  });

  test('the start of room history alone does not make it all unread', () {
    final raw = room(read: null, fully: null, unread: 1);
    window(tracker, raw);
    expect(tracker.project(raw).unreadCount, 1);
    expect(tracker.firstUnread(raw.id), ids.last);
    viewed(tracker, ids.first);
    expect(tracker.project(raw).unreadCount, 1);
    viewed(tracker, ids.last);
    expect(tracker.project(raw).unreadCount, 0);
    expect(tracker.firstUnread(raw.id), isNull);
    expect(tracker.forRoom(raw.id)!.fullyRead, ids.first);
  });

  test('a fully-read change while closed releases the saved unread range', () {
    final raw = room(read: 'old-marker', fully: 'old-marker', unread: 40);
    window(tracker, raw, start: false);
    final restored = ReadTracker(tracker.progress);
    addTearDown(restored.dispose);
    final caughtUp = room(read: 'new-marker', fully: 'new-marker', unread: 1);
    window(restored, caughtUp, start: false);
    expect(restored.project(caughtUp).unreadCount, 1);
    expect(restored.firstUnread(raw.id), ids.last);
  });

  test(
    'rolling and restoring a window retains real skipped messages exactly once',
    () {
      final raw = room(read: 'hidden', fully: 'hidden', unread: 3);
      window(tracker, raw, start: false);
      viewed(tracker, ids.last);
      final echo = room(read: ids.last, fully: 'hidden', unread: 0);
      window(tracker, echo, events: ids.sublist(2), start: false);
      expect(tracker.project(echo).unreadCount, 2);
      final restored = ReadTracker({
        raw.id: RoomReadProgress.fromJson(tracker.forRoom(raw.id)!.toJson()),
      });
      addTearDown(restored.dispose);
      for (final events in [ids.sublist(2), ids, ids.sublist(2), ids]) {
        window(restored, echo, events: events, start: false);
        expect(restored.project(echo).unreadCount, 2);
      }
      expect(restored.firstUnread(raw.id), ids[1]);
    },
  );
  test('unseen gaps survive rolling out of the window and follow remote full reads', () {
    final raw = room();
    window(tracker, raw, start: false);
    viewed(tracker, r'$b');
    viewed(tracker, r'$a');
    final next = room(read: r'$a', unread: 0);
    window(tracker, next, events: [r'$b', r'$a'], start: false);
    expect(tracker.forRoom(raw.id)!.olderUnread, 1);
    expect(tracker.project(next).unreadCount, 1);
    final remote = room(read: r'$a', fully: r'$a', unread: 0);
    tracker.roomUpdate(remote);
    expect(tracker.project(remote).unreadCount, 0);
  });
}
