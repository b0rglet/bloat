// Credentials travel only over the fixture's private stdin pipe.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bloat_matrix/bloat_matrix.dart';

import 'lib/probe_runtime.dart';

Future<void> main() async {
  final owners = <ChatSession>[];
  final subscriptions = <StreamSubscription<Object?>>[];
  Object? streamError;
  var stage = 'setup';
  void check(bool condition) {
    if (!condition) throw StateError('Poll fixture check failed.');
  }

  void marker(String value) {
    stage = value;
    writeProbeRecord('bloat_polls', {'stage': stage});
  }

  Future<void> until(bool Function() predicate) => waitForProbe(
    predicate,
    timeout: const Duration(seconds: 75),
    interval: const Duration(milliseconds: 30),
    failed: () => streamError != null,
    failure: () => StateError('Poll fixture timed out.'),
  );
  Future<void> invalid(Future<void> Function() action) async {
    try {
      await action();
    } on CoreError catch (e) {
      check(e.kind == CoreErrorKind.invalidInput);
      return;
    }
    throw StateError('Invalid poll operation was accepted.');
  }

  try {
    final config = await readProbeConfiguration();
    final server = Uri.parse(config['server'] as String);
    final peerServer = Uri.parse(config['peer_server'] as String);
    check(
      server.scheme == 'http' &&
          server.host == '127.0.0.1' &&
          peerServer.scheme == 'http' &&
          peerServer.host == '127.0.0.1' &&
          !await Directory(config['path'] as String).exists(),
    );
    final room = config['room'] as String;
    Future<void> network(bool online) async {
      final client = HttpClient();
      try {
        final request = await client.postUrl(
          server.resolve('/__bloat_test__/network'),
        );
        request.headers.set(
          'X-Bloat-Test-Control',
          config['control'] as String,
        );
        request.headers.contentType = ContentType.json;
        request.write(jsonEncode({'online': online}));
        final response = await request.close();
        check(response.statusCode == 200);
        await response.drain<void>();
      } finally {
        client.close(force: true);
      }
    }

    final timelines = <List<TimelineMessage>>[[], []];
    final notifications = <IncomingNotification>[];
    RoomSummary? peerSummary;
    for (var index = 0; index < 2; index++) {
      final owner = await ChatSession.login(
        homeserver: index == 0 ? server.toString() : peerServer.toString(),
        username: index == 0 ? 'alice' : 'bob',
        password: config['password'] as String,
        dataPath: '${config['path']}/$index',
        storeSecret: config[index == 0 ? 'secret' : 'peer_secret'] as String,
      );
      owners.add(owner);
      final current = index;
      bool joined = false;
      subscriptions.add(
        owner.watchRooms().listen((u) {
          final summary = u.rooms.where((r) => r.id == room).firstOrNull;
          if (current == 1) peerSummary = summary;
          joined = summary != null;
        }, onError: (Object e) => streamError = e),
      );
      await until(() => joined);
      await owner.recoverKeys(
        recoveryKey:
            config[index == 0 ? 'recovery' : 'peer_recovery'] as String,
      );
      if (index == 1) {
        subscriptions.add(
          owner.watchNotifications().listen(
            notifications.add,
            onError: (Object e) => streamError = e,
          ),
        );
      }
      subscriptions.add(
        owner
            .watchTimeline(roomId: room, subscriptionId: 1)
            .listen(
              (u) => timelines[current] = u.messages,
              onError: (Object e) => streamError = e,
            ),
      );
    }
    final alice = owners[0], bob = owners[1];
    TimelineMessage? message(int user, String question) =>
        timelines[user].where((m) => m.body == question).firstOrNull;
    Poll? poll(int user, String question) => message(user, question)?.poll;
    Future<void> requirePollNotification(
      TimelineMessage event, {
      String? threadRoot,
    }) async {
      await until(
        () => notifications.any(
          (n) => n.eventId == event.eventId && n.body == event.body,
        ),
      );
      final notice = notifications.singleWhere(
        (n) => n.eventId == event.eventId,
      );
      check(
        notice.roomId == room &&
            notice.senderId == event.senderId &&
            notice.threadRootId == threadRoot &&
            notice.authenticity != MessageAuthenticity.unknown &&
            notice.authenticity != MessageAuthenticity.sentInClear,
      );
    }

    marker('notification_text_control');
    await alice.sendText(roomId: room, body: 'Poll notification text control');
    await until(
      () =>
          notifications.any((n) => n.body == 'Poll notification text control'),
    );
    marker('create_and_vote');
    await alice.createPoll(
      roomId: room,
      question: 'Encrypted lunch?',
      answers: ['Pizza', 'Soup'],
      maxSelections: 2,
    );
    await until(
      () =>
          message(0, 'Encrypted lunch?')?.eventId != null &&
          poll(0, 'Encrypted lunch?')?.canVote == true &&
          poll(1, 'Encrypted lunch?')?.canVote == true,
    );
    final a = message(0, 'Encrypted lunch?')!,
        b = message(1, 'Encrypted lunch?')!;
    check(
      a.authenticity != MessageAuthenticity.sentInClear &&
          b.authenticity != MessageAuthenticity.sentInClear,
    );
    check(a.kind == MessageKind.poll && a.poll!.canEnd && !b.poll!.canEnd);
    marker('room_poll_notification');
    await requirePollNotification(b);
    final ids = a.poll!.answers.map((a) => a.id).toList();
    await invalid(
      () => bob.votePoll(roomId: room, messageId: b.id, answers: ['unknown']),
    );
    await invalid(() => bob.endPoll(roomId: room, messageId: b.id));
    await invalid(
      () => alice.votePoll(roomId: room, messageId: 'stale-row', answers: ids),
    );
    await bob.votePoll(roomId: room, messageId: b.id, answers: ids);
    await until(
      () =>
          poll(0, 'Encrypted lunch?')?.answers.every((a) => a.votes == 1) ==
          true,
    );
    check(poll(0, 'Encrypted lunch?')!.totalVoters == 1);
    await bob.votePoll(roomId: room, messageId: b.id, answers: [ids.last]);
    await until(() => poll(0, 'Encrypted lunch?')?.answers.first.votes == 0);
    await bob.votePoll(roomId: room, messageId: b.id, answers: []);
    await until(() => poll(0, 'Encrypted lunch?')?.totalVoters == 0);
    marker('withdrawal_and_single_choice');
    await alice.createPoll(
      roomId: room,
      question: 'Hidden choice?',
      answers: ['Yes', 'No'],
      hideResults: true,
    );
    await until(
      () =>
          poll(0, 'Hidden choice?')?.canVote == true &&
          poll(1, 'Hidden choice?')?.canVote == true,
    );
    final ha = message(0, 'Hidden choice?')!,
        hb = message(1, 'Hidden choice?')!;
    await requirePollNotification(hb);
    final hiddenIds = ha.poll!.answers.map((a) => a.id).toList();
    await invalid(
      () => bob.votePoll(roomId: room, messageId: hb.id, answers: hiddenIds),
    );
    await bob.votePoll(
      roomId: room,
      messageId: hb.id,
      answers: [hiddenIds.first],
    );
    await until(
      () =>
          poll(1, 'Hidden choice?')?.answers.first.selected == true &&
          message(1, 'Hidden choice?')!.pendingChanges.isEmpty,
    );
    check(
      !poll(0, 'Hidden choice?')!.resultsVisible &&
          poll(0, 'Hidden choice?')!.totalVoters == 0,
    );
    check(poll(1, 'Hidden choice?')!.answers.every((a) => a.votes == 0));
    await alice.endPoll(roomId: room, messageId: ha.id);
    await until(
      () =>
          poll(0, 'Hidden choice?')?.closed == true &&
          poll(1, 'Hidden choice?')?.closed == true,
    );
    check(
      poll(0, 'Hidden choice?')!.resultsVisible &&
          poll(0, 'Hidden choice?')!.totalVoters == 1,
    );
    await invalid(
      () => bob.votePoll(
        roomId: room,
        messageId: hb.id,
        answers: [hiddenIds.last],
      ),
    );
    marker('offline_closure_cancellation');
    await network(false);
    try {
      await alice.endPoll(roomId: room, messageId: a.id);
      marker('wait_for_queued_closure');
      await until(
        () => message(
          0,
          'Encrypted lunch?',
        )!.pendingChanges.any((c) => c.kind == 'poll closure'),
      );
      marker('queued_closure_is_open');
      check(!poll(0, 'Encrypted lunch?')!.closed);
      final pending = message(
        0,
        'Encrypted lunch?',
      )!.pendingChanges.firstWhere((c) => c.kind == 'poll closure');
      marker('cancel_queued_closure');
      await alice.cancelMessage(
        roomId: room,
        transactionId: pending.transactionId,
      );
      marker('wait_for_closure_removal');
      await until(() => message(0, 'Encrypted lunch?')!.pendingChanges.isEmpty);
      check(!poll(0, 'Encrypted lunch?')!.closed);
      marker('queue_offline_vote');
      await alice.votePoll(roomId: room, messageId: a.id, answers: [ids.first]);
      await until(
        () => message(
          0,
          'Encrypted lunch?',
        )!.pendingChanges.any((c) => c.kind == 'vote'),
      );
    } finally {
      await network(true);
    }
    marker('deliver_offline_vote');
    await until(
      () =>
          poll(1, 'Encrypted lunch?')?.answers.first.votes == 1 &&
          poll(0, 'Encrypted lunch?')?.closed == false &&
          poll(1, 'Encrypted lunch?')?.closed == false,
    );
    marker('thread_poll_and_cancelled_subscription');
    final views = <ChatSession>[];
    final threadRows = <List<TimelineMessage>>[[], []];
    final threadReady = [false, false];
    final threadSubscriptions = <StreamSubscription<TimelineUpdate>>[];
    for (var index = 0; index < 2; index++) {
      final view = await owners[index].createTimelineView();
      owners.add(view);
      views.add(view);
      final current = index;
      threadSubscriptions.add(
        view
            .watchTimeline(
              roomId: room,
              subscriptionId: 1,
              threadRootId: a.eventId,
            )
            .listen((u) {
              threadRows[current] = u.messages;
              threadReady[current] = true;
            }, onError: (Object e) => streamError = e),
      );
    }
    subscriptions.addAll(threadSubscriptions);
    await until(() => threadReady.every((ready) => ready));
    // Match the app's viewport prefetch: a new subscription alone does not
    // fetch the thread root and its earlier relations.
    await Future.wait(views.map((view) => view.loadEarlier(subscriptionId: 1)));
    marker('create_thread_poll');
    await views[0].createPoll(
      roomId: room,
      threadRootId: a.eventId,
      question: 'Thread choice?',
      answers: ['A', 'B'],
    );
    TimelineMessage? threaded(int user) =>
        threadRows[user].where((m) => m.body == 'Thread choice?').firstOrNull;
    marker('wait_for_thread_poll');
    await until(() => threaded(1)?.poll?.canVote == true);
    marker('check_thread_relation');
    check(threaded(1)!.threadRootId == a.eventId);
    marker('thread_poll_notification');
    final threadPollEvent = threaded(1)!;
    await requirePollNotification(threadPollEvent, threadRoot: a.eventId);
    int? peerThreadUnread() => peerSummary?.unreadThreads
        .where((item) => item.root == a.eventId)
        .firstOrNull
        ?.unread;
    await until(() => (peerThreadUnread() ?? 0) > 0);
    marker('legacy_room_read_covers_earlier_thread_reply');
    const boundaryText = 'Room boundary after thread poll';
    await alice.sendText(roomId: room, body: boundaryText);
    await until(() => message(1, boundaryText)?.eventId != null);
    final boundary = message(1, boundaryText)!.eventId!;
    // Exercise a legacy client's room-wide receipt on the disposable
    // homeserver. The normal Bloat room API now sends a main-scoped receipt.
    final record = jsonDecode((await bob.sessionRecord()).sessionJson) as Map;
    final http = HttpClient();
    try {
      final request = await http.postUrl(
        peerServer.replace(
          pathSegments: [
            '_matrix',
            'client',
            'v3',
            'rooms',
            room,
            'receipt',
            'm.read.private',
            boundary,
          ],
        ),
      );
      request.headers.set(
        HttpHeaders.authorizationHeader,
        'Bearer ${record['session']['access_token']}',
      );
      request.headers.contentType = ContentType.json;
      request.write('{}');
      final result = await request.close();
      check(result.statusCode == HttpStatus.ok);
      await result.drain<void>();
    } finally {
      http.close(force: true);
    }
    await until(() => peerThreadUnread() == null);
    marker('vote_in_thread');
    await views[1].votePoll(
      roomId: room,
      messageId: threaded(1)!.id,
      answers: [threaded(1)!.poll!.answers.first.id],
    );
    marker('wait_for_thread_vote');
    await until(() => threaded(0)?.poll?.totalVoters == 1);
    marker('open_thread_root_poll');
    Poll? peerThreadRoot() =>
        threadRows[1].where((m) => m.eventId == a.eventId).firstOrNull?.poll;
    // Match the thread controller's bounded warm-up. A relations page can
    // contain only votes, so a successful page need not add any visible row.
    var atThreadStart = false;
    for (
      var page = 0;
      page < 20 && !atThreadStart && peerThreadRoot() == null;
      page++
    ) {
      atThreadStart = await views[1].loadEarlier(subscriptionId: 1);
      await Future<void>.delayed(Duration.zero);
    }
    await until(() => peerThreadRoot() != null);
    check(peerThreadRoot()!.closed == false);
    marker('cancel_thread_subscription');
    threadSubscriptions[0].pause();
    await threadSubscriptions[0].cancel().timeout(const Duration(seconds: 10));
    subscriptions.remove(threadSubscriptions[0]);
    await views[0].shutdown();
    views[0].dispose();
    owners.remove(views[0]);
    marker('close_room_poll_after_view_shutdown');
    await alice.endPoll(roomId: room, messageId: a.id);
    await until(() => poll(1, 'Encrypted lunch?')?.closed == true);
    marker('closed_poll_reaches_open_thread');
    await until(() => peerThreadRoot()?.closed == true);
    final afterClosure = (await bob.listThreads(room)).items
        .singleWhere((thread) => thread.root.eventId == a.eventId);
    check(afterClosure.readCounts?.unread == 0);
    check(peerThreadUnread() == null);
    marker('redact_poll');
    await alice.redactMessage(roomId: room, messageId: ha.id);
    await until(
      () => timelines[1].any(
        (m) =>
            m.eventId == ha.eventId &&
            m.kind == MessageKind.redacted &&
            m.poll == null,
      ),
    );
    marker('notification_delivery_control');
    await alice.sendText(
      roomId: room,
      body: 'Poll notification delivery complete',
    );
    await until(
      () => notifications.any(
        (n) => n.body == 'Poll notification delivery complete',
      ),
    );
    for (final event in [b, hb, threadPollEvent]) {
      check(notifications.where((n) => n.eventId == event.eventId).length == 1);
    }
    writeProbeRecord('bloat_polls', {
      'passed': true,
      'encrypted_votes': true,
      'vote_change_and_withdrawal': true,
      'hidden_results': true,
      'closed_poll_guard': true,
      'offline_queue_and_closure_cancellation': true,
      'thread_polls': true,
      'thread_root_in_native_window': true,
      'legacy_receipt_covers_reply_and_poll_end_stays_read': true,
      'encrypted_room_and_thread_notifications': true,
      'paused_subscription_cancellation': true,
      'redaction': true,
    });
  } catch (error) {
    writeProbeRecord('bloat_polls', {
      'passed': false,
      'stage': stage,
      'category': probeErrorCategory(error),
    });
    exitCode = 1;
  } finally {
    for (final sub in subscriptions.reversed) {
      await sub.cancel();
    }
    for (final owner in owners.reversed) {
      await owner.shutdown();
      owner.dispose();
    }
  }
}
