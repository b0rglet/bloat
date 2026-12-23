// Disposable encrypted concurrent timelines through the public manual ABI.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:bloat_matrix/bloat_matrix.dart';

import 'lib/probe_runtime.dart';

void check(bool value, [String message = 'Thread fixture assertion failed.']) {
  if (!value) throw StateError(message);
}

void marker(String stage) =>
    writeProbeRecord('bloat_threads', {'stage': stage});
Future<void> until(
  bool Function() predicate, [
  Object? Function()? error,
  String stage = 'Thread fixture',
]) => waitForProbe(
  predicate,
  timeout: const Duration(seconds: 75),
  interval: const Duration(milliseconds: 25),
  failed: () => error?.call() != null,
  failure: () {
    final failure = error?.call();
    final kind = failure is CoreError
        ? failure.kind.name
        : failure?.runtimeType;
    return StateError('$stage state was not reached (error: $kind).');
  },
);

Future<ChatSession> login(Map<String, dynamic> c, String suffix) =>
    ChatSession.login(
      homeserver: c['server'] as String,
      username: 'alice',
      password: c['password'] as String,
      dataPath: '${c['path']}$suffix',
      storeSecret: c['secret'] as String,
    );
Future<void> abandonedView((SendPort, Map<String, dynamic>) input) async {
  final c = input.$2;
  final parent = await login(c, '-isolate');
  bool ready = false;
  parent.watchRooms().listen(
    (u) => ready = u.rooms.any((r) => r.id == c['room']),
  );
  await until(() => ready);
  final view = await parent.createTimelineView();
  late StreamSubscription<TimelineUpdate> sub;
  sub = view
      .watchTimeline(
        roomId: c['room'] as String,
        subscriptionId: 1,
        threadRootId: c['root'] as String,
      )
      .listen((_) {
        sub.pause();
        input.$1.send(true);
      });
  StreamSubscription<ThreadNameState>? names;
  names = parent
      .watchThreadName(c['room'] as String, c['root'] as String)
      .listen((_) => names!.pause());
}

Future<void> main() async {
  ChatSession? parent, view;
  StreamSubscription<RoomUpdate>? rooms;
  StreamSubscription<TimelineUpdate>? mainSub, threadSub;
  StreamSubscription<IncomingNotification>? notifications;
  bool passed = false;
  try {
    final c = await readProbeConfiguration();
    final server = Uri.parse(c['server'] as String);
    check(
      server.scheme == 'http' &&
          server.host == '127.0.0.1' &&
          !await Directory(c['path'] as String).exists(),
    );
    final room = c['room'] as String, root = c['root'] as String;
    Future<Map<String, dynamic>> control(
      String endpoint,
      Map<String, Object?> payload,
    ) async {
      final client = HttpClient();
      try {
        final request = await client.postUrl(
          server.resolve('/__bloat_test__/$endpoint'),
        );
        request.headers.set('X-Bloat-Test-Control', c['control'] as String);
        request.headers.contentType = ContentType.json;
        final bytes = utf8.encode(jsonEncode(payload));
        request.contentLength = bytes.length;
        request.add(bytes);
        final response = await request.close();
        check(response.statusCode == 200);
        return jsonDecode(await utf8.decodeStream(response))
            as Map<String, dynamic>;
      } finally {
        client.close(force: true);
      }
    }

    Future<void> network(bool online) async {
      await control('network', {'online': online});
    }

    Object? error;
    List<RoomSummary> summaries = [];
    final receivedNotifications = <IncomingNotification>[];
    parent = await login(c, '');
    marker('session_open');
    rooms = parent.watchRooms().listen(
      (u) => summaries = u.rooms,
      onError: (Object e) => error = e,
    );
    await until(() => summaries.any((r) => r.id == room), () => error);
    check(
      await parent.failedRoomSend(room) == null,
      'Fresh room has a failed send',
    );
    marker('joined');
    await parent.recoverKeys(recoveryKey: c['recovery'] as String);
    marker('recovered');
    marker('unopened_thread');
    bool hasThreadNotice(List<RoomSummary> rooms) => rooms.any(
      (r) =>
          r.id == room &&
          r.unreadThreads.any(
            (item) =>
                item.root == root && item.unread > 0 && item.notifications > 0,
          ),
    );
    await until(
      () => hasThreadNotice(summaries),
      () => error,
      'Unread encrypted thread before opening any timeline',
    );
    final saved = await parent.sessionRecord();
    await rooms.cancel();
    await parent.shutdown();
    parent.dispose();
    parent = await ChatSession.restore(
      homeserver: c['server'] as String,
      sessionJson: saved.sessionJson,
      dataPath: c['path'] as String,
      storeSecret: c['secret'] as String,
    );
    final initial = Completer<List<RoomSummary>>();
    bool restoredOnline = false;
    RoomSendIssue? sendIssue;
    rooms = parent.watchRooms().listen((u) {
      summaries = u.rooms;
      if (u.sendIssues case final issues?) {
        sendIssue = issues.where((issue) => issue.roomId == room).firstOrNull;
      }
      restoredOnline = u.status == SyncStatus.online;
      if (!initial.isCompleted) initial.complete(summaries);
    }, onError: (Object e) => error = e);
    check(
      hasThreadNotice(
        await initial.future.timeout(const Duration(seconds: 10)),
      ),
      'First restored room snapshot lost persisted thread notifications',
    );
    notifications = parent.watchNotifications().listen((value) {
      if (value.body == 'Concurrent room message' ||
          value.body == 'Concurrent peer reply') {
        receivedNotifications.add(value);
      }
    }, onError: (Object e) => error = e);
    List<TimelineMessage> main = [], thread = [];
    mainSub = parent
        .watchTimeline(roomId: room, subscriptionId: 1)
        .listen((u) => main = u.messages, onError: (Object e) => error = e);
    await until(
      () => main.any(
        (m) => m.eventId == root && m.body == 'Concurrent thread root',
      ),
      () => error,
    );
    marker('main_ready');
    view = await parent.createTimelineView();
    marker('view_created');
    bool rejected = false;
    try {
      await view.watchRooms().first;
    } on CoreError catch (e) {
      rejected = e.kind == CoreErrorKind.invalidInput;
    }
    check(rejected);
    marker('sync_guard_passed');
    rejected = false;
    try {
      await parent.createTimelineView();
    } on CoreError catch (e) {
      rejected = e.kind == CoreErrorKind.invalidInput;
    }
    check(rejected);
    marker('slot_guard_passed');
    var threadLoaded = false;
    threadSub = view
        .watchTimeline(roomId: room, subscriptionId: 1, threadRootId: root)
        .listen((u) {
          thread = u.messages;
          threadLoaded = true;
        }, onError: (Object e) => error = e);
    await until(() => threadLoaded, () => error);
    // Thread pagination loads the root plus relations, as the app's viewport
    // prefetch does. Opening a subscription alone does not fetch that context.
    await view.loadEarlier(subscriptionId: 1);
    await until(() => thread.any((m) => m.eventId == root), () => error);
    final mainRoot = main.singleWhere((m) => m.eventId == root);
    final sideRoot = thread.singleWhere((m) => m.eventId == root);
    check(
      mainRoot.id != sideRoot.id,
      'Independent timelines reused a row handle',
    );
    for (final (owner, foreign) in [(view, mainRoot), (parent, sideRoot)]) {
      rejected = false;
      try {
        await owner.toggleReaction(
          roomId: room,
          messageId: foreign.id,
          key: '👍',
        );
      } on CoreError catch (e) {
        rejected = e.kind == CoreErrorKind.invalidInput;
      }
      check(rejected, 'A row handle was accepted by another timeline');
    }
    marker('action_owner_guard_passed');
    await until(
      () => restoredOnline,
      () => error,
      'Restored account sync ready for notifications',
    );
    marker('watching');
    await until(
      () =>
          main.any((m) => m.body == 'Concurrent room message') &&
          thread.any((m) => m.body == 'Concurrent peer reply'),
      () => error,
    );
    check(!thread.any((m) => m.body == 'Concurrent room message'));
    await until(
      () =>
          receivedNotifications.any(
            (n) => n.body == 'Concurrent room message',
          ) &&
          receivedNotifications.any((n) => n.body == 'Concurrent peer reply'),
      () => error,
      'Expected decrypted room and thread notification previews',
    );
    final roomNotice = receivedNotifications.firstWhere(
      (n) => n.body == 'Concurrent room message',
    );
    final threadNotice = receivedNotifications.firstWhere(
      (n) => n.body == 'Concurrent peer reply',
    );
    check(
      roomNotice.roomId == room &&
          roomNotice.threadRootId == null &&
          roomNotice.eventId ==
              main
                  .singleWhere((m) => m.body == 'Concurrent room message')
                  .eventId,
      'Ordinary notification changed its room, event or thread scope',
    );
    check(
      threadNotice.roomId == room &&
          threadNotice.threadRootId == root &&
          threadNotice.eventId ==
              thread
                  .singleWhere((m) => m.body == 'Concurrent peer reply')
                  .eventId,
      'Encrypted thread notification lost its validated thread root',
    );
    notifications.pause();
    await notifications.cancel().timeout(const Duration(seconds: 10));
    notifications = null;
    marker('thread_notifications_decoded_and_cancelled');
    ThreadNameState? threadName;
    final nameSubscription = parent
        .watchThreadName(room, root)
        .listen(
          (value) => threadName = value,
          onError: (Object e) => error = e,
        );
    try {
      await until(
        () => threadName?.canRename == true,
        () => error,
        'Thread naming permissions',
      );
      final before = (await parent.listThreads(room)).items
          .singleWhere((item) => item.root.eventId == root);
      await parent.setThreadName(
        room,
        root,
        '  Encrypted release planning 🧵  ',
      );
      await until(
        () =>
            threadName?.name == 'Encrypted release planning 🧵' &&
            threadName?.pendingName == null,
        () => error,
        'Encrypted thread name sync',
      );
      final after = (await parent.listThreads(room)).items
          .singleWhere((item) => item.root.eventId == root);
      check(
        before.replyCount == after.replyCount,
        'Naming changed the thread reply count',
      );
      check(
        !main.any((m) => m.body.contains('Encrypted release planning')) &&
            !thread.any((m) => m.body.contains('Encrypted release planning')),
        'Naming leaked into message rows',
      );
      marker('long_name_history');
      await until(
        () => main.any((m) => m.body == 'Ready for long name history'),
        () => error,
      );
      final historicalName = await parent
          .watchThreadName(room, root)
          .first
          .timeout(const Duration(seconds: 30));
      check(
        historicalName.name == 'Encrypted release planning 🧵' &&
            historicalName.error == null,
        'Previously redacted names hid the active name',
      );
      marker('long_name_history_resolved');
      await parent.setThreadName(room, root, '');
      await until(
        () => threadName?.name == null && threadName?.pendingName == null,
        () => error,
        'Clear thread name',
      );
      marker('reject_thread_name');
      await until(
        () => main.any((m) => m.body == 'Ready for rejected thread name'),
        () => error,
      );
      await parent.setThreadName(room, root, 'Rejected fixture name');
      await until(() => threadName?.sendFailed == true, () => error);
      final failedName = await parent.failedRoomSend(room);
      check(failedName?.kind == 'thread name');
      check(
        await parent.recoverRoomSend(
          roomId: room,
          transactionId: failedName!.transactionId,
          action: SendRecoveryAction.discard,
          reviewToken: failedName.reviewToken!,
        ),
      );
      await until(() => threadName?.pendingName == null, () => error);
      await parent.sendText(roomId: room, body: 'Send after cancelled name');
      await until(
        () => main.any(
          (m) => m.body == 'Send after cancelled name' && m.eventId != null,
        ),
        () => error,
        'Room delivery after cancelling a failed thread name',
      );
      marker('cancelled_thread_name_released_queue');
      marker('encrypted_thread_names_and_clear');
      nameSubscription.pause();
      await nameSubscription.cancel().timeout(const Duration(seconds: 10));
      final reloaded = await parent
          .watchThreadName(room, root)
          .first
          .timeout(const Duration(seconds: 15));
      check(
        reloaded.name == null && reloaded.canRename,
        'Thread name stream failed after cancellation',
      );
      marker('thread_name_stream_cancelled_and_reopened');
    } finally {
      await nameSubscription.cancel();
    }
    await view.sendThreadText(
      roomId: room,
      rootEventId: root,
      body: 'Concurrent own reply',
    );
    await until(
      () => thread.any(
        (m) =>
            m.body == 'Concurrent own reply' &&
            m.status == MessageStatus.sent &&
            m.eventId != null,
      ),
      () => error,
    );
    final own = thread.singleWhere((m) => m.body == 'Concurrent own reply');
    check(own.threadRootId == root);
    ThreadPreview? originalLatest;
    final originalDeadline = DateTime.now().add(const Duration(seconds: 75));
    while (DateTime.now().isBefore(originalDeadline)) {
      originalLatest = (await parent.listThreads(room)).items
          .where((item) => item.root.eventId == root)
          .firstOrNull
          ?.latest;
      if (originalLatest?.eventId == own.eventId) break;
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
    check(originalLatest?.eventId == own.eventId);
    await view.editMessage(
      roomId: room,
      messageId: own.id,
      body: 'Concurrent own reply edited',
    );
    await until(
      () => thread.any(
        (m) => m.body == 'Concurrent own reply edited' && m.edited,
      ),
      () => error,
    );
    marker('thread_preview_edits');
    await until(
      () => main.any(
        (m) =>
            m.eventId == root &&
            m.body == 'Concurrent thread root edited' &&
            m.edited,
      ),
      () => error,
    );
    ThreadSummary? editedSummary;
    final previewDeadline = DateTime.now().add(const Duration(seconds: 75));
    while (DateTime.now().isBefore(previewDeadline)) {
      editedSummary = (await parent.listThreads(room)).items
          .where((item) => item.root.eventId == root)
          .firstOrNull;
      if (editedSummary?.root.body == 'Concurrent thread root edited' &&
          editedSummary?.latest?.body == 'Concurrent own reply edited') {
        break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
    check(
      editedSummary?.root.body == 'Concurrent thread root edited' &&
          editedSummary?.root.timestampMs == mainRoot.timestampMs &&
          editedSummary?.latest?.body == 'Concurrent own reply edited' &&
          editedSummary?.latest?.eventId == own.eventId &&
          editedSummary?.latest?.timestampMs == originalLatest?.timestampMs,
      'Encrypted thread overview lost edited content or original identity',
    );
    marker('edited_thread_previews');
    final searchDeadline = DateTime.now().add(const Duration(seconds: 30));
    CachedSearchResult? hit;
    while (hit == null && DateTime.now().isBefore(searchDeadline)) {
      final page = await parent
          .searchCachedMessages('Concurrent own reply edited', roomId: room)
          .firstWhere((page) => page.complete)
          .timeout(const Duration(seconds: 15));
      hit = page.results
          .where((result) => result.eventId == own.eventId)
          .firstOrNull;
      if (hit == null) {
        await Future<void>.delayed(const Duration(milliseconds: 150));
      }
    }
    check(
      hit?.threadRoot == root,
      'Encrypted search lost the edited reply or its original thread root',
    );
    marker('edited_thread_search_target');
    check(
      main.every((m) => m.threadRootId == null || m.threadRootId == m.eventId),
    );
    check(main.any((m) => m.eventId == root));
    await view.sendThreadAttachment(
      roomId: room,
      rootEventId: root,
      name: 'thread-proof.bin',
      mime: 'application/octet-stream',
      bytes: Uint8List.fromList(List.generate(256 * 1024, (i) => i % 256)),
    );
    await until(
      () => thread.any(
        (m) => m.attachment?.name == 'thread-proof.bin' && m.eventId != null,
      ),
      () => error,
    );
    marker('encrypted_thread_attachment');
    final sentAttachment = thread.singleWhere(
      (m) => m.attachment?.name == 'thread-proof.bin' && m.eventId != null,
    );
    final gallery = await parent.roomMedia(room);
    final galleryAttachment = gallery.items.singleWhere(
      (item) => item.eventId == sentAttachment.eventId,
    );
    check(
      galleryAttachment.threadRoot == root &&
          galleryAttachment.attachment.encrypted,
      'Encrypted gallery attachment lost its original thread identity',
    );
    final directory = await parent.listThreads(room);
    check(directory.items.length == 1);
    final summary = directory.items.singleWhere(
      (item) => item.root.eventId == root,
    );
    check(
      summary.root.body == 'Concurrent thread root edited' &&
          summary.replyCount >= 2,
    );
    check(summary.latest?.kind == MessageKind.text);
    check(
      summary.readCounts != null &&
          summary.readCounts!.unread >= 0 &&
          summary.readCounts!.mentions >= 0,
    );
    marker('single_thread_directory');
    marker('overview_seed');
    ThreadPage page = directory;
    ThreadPage? older;
    final directoryDeadline = DateTime.now().add(const Duration(seconds: 120));
    while (DateTime.now().isBefore(directoryDeadline)) {
      page = await parent.listThreads(room);
      if (page.nextBatch != null) {
        older = await parent.listThreads(room, from: page.nextBatch);
        final all = [...page.items, ...older.items];
        if (all.map((item) => item.root.eventId).toSet().length >= 53 &&
            all.every((item) => item.root.kind == MessageKind.text)) {
          break;
        }
      }
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
    check(
      page.items.length == 50 &&
          page.nextBatch != null &&
          older != null &&
          older.items.isNotEmpty,
    );
    check(
      {
            ...page.items.map((item) => item.root.eventId),
            ...older!.items.map((item) => item.root.eventId),
          }.length ==
          53,
    );
    check(
      [
        ...page.items,
        ...older.items,
      ].every((item) => item.root.kind == MessageKind.text),
    );
    marker('overview_paginated');
    marker('long_thread_seed');
    await until(
      () => thread.any((m) => m.body == 'Navigation fixture 519'),
      () => error,
    );
    marker('long_tail_seen');
    final historyDeadline = DateTime.now().add(const Duration(seconds: 75));
    while ((thread.length < 500 ||
            thread.any((m) => m.eventId == own.eventId)) &&
        DateTime.now().isBefore(historyDeadline)) {
      await view.loadEarlier(subscriptionId: 1);
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    check(thread.length == 500, 'long-history bounded row count');
    check(
      !thread.any((m) => m.eventId == own.eventId),
      'old reply outside long-history window',
    );
    check(
      !thread.any((m) => m.eventId == root),
      'root outside long-history window',
    );
    await view.replyMessage(
      roomId: room,
      messageId: root,
      body: 'Quoted root outside the side window',
    );
    await until(
      () => thread.any(
        (m) =>
            m.body == 'Quoted root outside the side window' &&
            m.status == MessageStatus.sent &&
            m.eventId != null,
      ),
      () => error,
    );
    final rootReply = thread.singleWhere(
      (m) => m.body == 'Quoted root outside the side window',
    );
    check(
      rootReply.threadRootId == root && rootReply.reply?.eventId == root,
      'root quote must remain a reply inside the selected thread',
    );
    check(
      !main.any((m) => m.eventId == rootReply.eventId),
      'root quote must not become a main-room reply',
    );
    marker('borrowed_root_reply_passed');
    marker('long_window_filled');
    await threadSub.cancel();
    thread = [];
    threadSub = view
        .watchTimeline(
          roomId: room,
          subscriptionId: 3,
          threadRootId: root,
          eventId: own.eventId,
        )
        .listen((u) => thread = u.messages, onError: (Object e) => error = e);
    await until(
      () => thread.any(
        (m) =>
            m.eventId == own.eventId && m.body == 'Concurrent own reply edited',
      ),
      () => error,
      'Historical thread target',
    );
    marker('historical_target_loaded');
    check(
      thread.length <= 500 &&
          thread.every((m) => m.eventId == root || m.threadRootId == root),
    );
    await threadSub.cancel();
    thread = [];
    threadSub = view
        .watchTimeline(roomId: room, subscriptionId: 4, threadRootId: root)
        .listen((u) => thread = u.messages, onError: (Object e) => error = e);
    await until(
      () => thread.any(
        (m) =>
            m.eventId == rootReply.eventId &&
            m.body == 'Quoted root outside the side window',
      ),
      () => error,
      'Live thread after historical target',
    );
    marker('long_thread_history_passed');
    await until(
      () => thread.any(
        (m) =>
            m.body == 'Fresh unread peer reply' &&
            m.eventId != null &&
            m.threadRootId == root,
      ),
      () => error,
      'Fresh peer message for receipt checks',
    );

    final fullyRead = summaries
        .singleWhere((r) => r.id == room)
        .fullyReadEventId;
    await view.markThreadRead(
      roomId: room,
      rootEventId: root,
      eventId: own.eventId!,
      public: false,
    );
    await Future<void>.delayed(const Duration(milliseconds: 150));
    check(
      summaries.singleWhere((r) => r.id == room).fullyReadEventId == fullyRead,
    );
    final unreadBefore = (await parent.listThreads(room)).items
        .singleWhere((s) => s.root.eventId == root);
    check(
      unreadBefore.readCounts != null && unreadBefore.readCounts!.unread > 0,
      'Fresh peer message must be unread before advancing its receipt',
    );
    await until(
      () => summaries
          .singleWhere((r) => r.id == room)
          .unreadThreads
          .any((item) => item.root == root && item.unread > 0),
      () => error,
      'Account sidebar receives thread unread counts',
    );
    final lastReply = thread.lastWhere(
      (m) => m.threadRootId == root && m.eventId != null,
    );
    await view.markThreadRead(
      roomId: room,
      rootEventId: root,
      eventId: lastReply.eventId!,
      public: false,
    );
    final readDeadline = DateTime.now().add(const Duration(seconds: 15));
    var threadRead = false;
    while (DateTime.now().isBefore(readDeadline)) {
      final readSummary = (await parent.listThreads(room)).items
          .singleWhere((s) => s.root.eventId == root);
      threadRead = readSummary.readCounts?.unread == 0;
      if (threadRead) break;
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    check(threadRead, 'The SDK did not clear the thread unread count');
    await until(
      () => summaries
          .singleWhere((r) => r.id == room)
          .unreadThreads
          .every((item) => item.root != root),
      () => error,
      'Account sidebar clears the thread after its receipt',
    );
    check(
      summaries.singleWhere((r) => r.id == room).fullyReadEventId == fullyRead,
      'Reading a thread changed the room read marker',
    );
    marker('thread_unread_reconciled');
    threadSub.pause();
    marker('paused');
    await until(
      () => main.any((m) => m.body == 'Main stays live while thread paused'),
      () => error,
    );
    marker('main_live_during_pause');
    await threadSub.cancel().timeout(const Duration(seconds: 10));
    marker('paused_stream_cancelled');
    threadSub = null;
    thread = [];
    threadSub = view
        .watchTimeline(roomId: room, subscriptionId: 5, threadRootId: root)
        .listen((u) => thread = u.messages, onError: (Object e) => error = e);
    await until(
      () => thread.any((m) => m.body == 'Paused peer reply 7'),
      () => error,
    );
    marker('thread_reopened');
    await network(false);
    await view.sendThreadText(
      roomId: room,
      rootEventId: root,
      body: 'Durable thread reply after pane close',
    );
    await until(
      () => thread.any(
        (m) =>
            m.body == 'Durable thread reply after pane close' &&
            m.eventId == null,
      ),
      () => error,
    );
    final attachmentBytes = Uint8List.fromList(
      List.generate(256 * 1024 + 1, (i) => i % 256),
    );
    await view.sendAttachmentStream(
      roomId: room,
      threadRoot: root,
      name: 'durable-thread.bin',
      caption: 'Offline **thread caption**',
      mime: 'application/octet-stream',
      size: attachmentBytes.length,
      chunks: Stream.value(attachmentBytes),
    );
    await until(
      () => thread.any((m) => m.attachment?.name == 'durable-thread.bin'),
      () => error,
    );
    final queued = thread.singleWhere(
      (m) => m.attachment?.name == 'durable-thread.bin',
    );
    final preview = await view.downloadAttachment(
      roomId: room,
      messageId: queued.id,
      contentRevision: queued.attachment!.contentRevision,
    );
    check(
      preview.length == attachmentBytes.length &&
          preview.indexed.every((pair) => pair.$2 == attachmentBytes[pair.$1]),
      'Offline preview lost queued file bytes',
    );
    marker('offline_thread_queued');
    await view.shutdown();
    await threadSub.cancel();
    threadSub = null;
    view.dispose();
    view = null;
    await network(true);
    view = await parent.createTimelineView();
    thread = [];
    threadSub = view
        .watchTimeline(roomId: room, subscriptionId: 1, threadRootId: root)
        .listen((u) => thread = u.messages, onError: (Object e) => error = e);
    await until(
      () => thread.any(
        (m) =>
            m.body == 'Durable thread reply after pane close' &&
            m.status == MessageStatus.sent &&
            m.eventId != null,
      ),
      () => error,
    );
    await until(
      () => thread.any(
        (m) =>
            m.attachment?.name == 'durable-thread.bin' &&
            m.body == 'Offline **thread caption**' &&
            m.threadRootId == root &&
            m.status == MessageStatus.sent &&
            m.eventId != null,
      ),
      () => error,
    );
    final captioned = thread.singleWhere(
      (m) => m.attachment?.name == 'durable-thread.bin',
    );
    check(captioned.canEdit);
    final lastCaption = await view.latestEditPage(room, threadRoot: root);
    check(lastCaption.eventId == captioned.eventId);
    await view.editMessage(
      roomId: room,
      messageId: captioned.id,
      body: 'Corrected caption',
    );
    await until(
      () => thread.any(
        (m) =>
            m.eventId == captioned.eventId &&
            m.body == 'Corrected caption' &&
            m.attachment?.name == 'durable-thread.bin',
      ),
      () => error,
    );
    marker('reject_thread_edit');
    await until(
      () => main.any((m) => m.body == 'Ready for rejected thread edit'),
      () => error,
    );
    await view.editMessage(
      roomId: room,
      messageId: captioned.id,
      body: 'Rejected caption',
    );
    await until(
      () => thread.any(
        (m) =>
            m.eventId == captioned.eventId &&
            m.pendingChanges.any(
              (change) => change.kind == 'edit' && change.failed,
            ),
      ),
      () => error,
    );
    await threadSub.cancel();
    threadSub = null;
    await view.shutdown();
    view.dispose();
    view = null;
    check(
      main.every((m) => m.threadRootId == null || m.threadRootId == m.eventId),
    );
    // A thread failure still blocks the main room after the view closes.
    // Only explicit review should expose the waiting text or a recovery token.
    const waitingBody = 'Room send queue remains active';
    final initialReview = await parent.failedRoomSend(room);
    check(initialReview?.kind == 'edit' && initialReview?.waitingCount == 0);
    await parent.sendText(roomId: room, body: waitingBody);
    await until(
      () =>
          sendIssue?.transactionId == initialReview!.transactionId &&
          sendIssue?.waitingCount == 1,
      () => error,
      'Room summary shows the failed edit and waiting send',
    );
    check(sendIssue!.waiting.isEmpty && sendIssue!.reviewToken == null);
    final blocked = await parent.failedRoomSend(room);
    check(
      blocked != null &&
          blocked.waiting.single.preview == waitingBody &&
          blocked.kind == 'edit' &&
          blocked.failed &&
          blocked.canRetry,
    );
    check(
      !await parent.recoverRoomSend(
        roomId: room,
        transactionId: blocked!.transactionId,
        action: SendRecoveryAction.discard,
        reviewToken: initialReview!.reviewToken!,
      ),
    );
    check(
      await parent.recoverRoomSend(
        roomId: room,
        transactionId: blocked.transactionId,
        action: SendRecoveryAction.discard,
        reviewToken: blocked.reviewToken!,
      ),
    );
    check(await parent.failedRoomSend(room) == null);
    await until(
      () => sendIssue == null,
      () => error,
      'Account clears the send warning after recovery',
    );
    await until(
      () => main.any(
        (m) =>
            m.body == waitingBody &&
            m.status == MessageStatus.sent &&
            m.eventId != null,
      ),
      () => error,
    );
    final lastMain = await parent.latestEditPage(room);
    check(
      lastMain.eventId ==
          main.singleWhere((m) => m.body == waitingBody).eventId,
    );
    marker('queue_survived');
    view = await parent.createTimelineView();
    thread = [];
    threadSub = view
        .watchTimeline(
          roomId: room,
          subscriptionId: 6,
          threadRootId: root,
          eventId: captioned.eventId,
        )
        .listen(
          (update) => thread = update.messages,
          onError: (Object e) => error = e,
        );
    await until(
      () => thread.any((row) => row.eventId == captioned.eventId),
      () => error,
    );
    final boundary = await control('room', {
      'phase': 'stage_uncached_thread_reply',
    });
    final added = boundary['event'] as String;
    try {
      check(
        !thread.any((row) => row.eventId == added),
        'New reply escaped the sync gate',
      );
      await view.loadNewer(subscriptionId: 6);
      await until(() => thread.any((row) => row.eventId == added), () => error);
    } finally {
      final counts = await control('room', {'phase': 'release_thread_page'});
      check(
        counts['messages'] == 0 && (counts['relations'] as int) > 0,
        'Focused thread used room pagination',
      );
    }
    await threadSub.cancel();
    marker('cached_thread_pages_relations');
    final done = Completer<void>();
    bool opened = false;
    threadSub = view
        .watchTimeline(roomId: room, subscriptionId: 7, threadRootId: root)
        .listen(
          (_) => opened = true,
          onError: (Object e) => error = e,
          onDone: done.complete,
        );
    final namesDone = Completer<void>();
    var hasName = false;
    final names = parent
        .watchThreadName(room, root)
        .listen(
          (_) => hasName = true,
          onError: (Object e) => error = e,
          onDone: namesDone.complete,
        );
    await until(() => opened && hasName, () => error);
    await parent.shutdown();
    await namesDone.future.timeout(const Duration(seconds: 10));
    await names.cancel();
    await done.future.timeout(const Duration(seconds: 10));
    rejected = false;
    try {
      await view.sendThreadText(
        roomId: room,
        rootEventId: root,
        body: 'Must never send',
      );
    } on CoreError catch (e) {
      rejected = e.kind == CoreErrorKind.closed;
    }
    check(rejected);
    marker('parent_cancelled_view');
    final port = ReceivePort();
    final isolate = await Isolate.spawn(abandonedView, (port.sendPort, c));
    try {
      check(await port.first.timeout(const Duration(seconds: 90)) == true);
    } finally {
      isolate.kill(priority: Isolate.immediate);
      port.close();
    }
    // A dropped VM stream/owner must not poison subsequent bridge requests.
    await coreVersion().timeout(const Duration(seconds: 10));
    marker('isolate_teardown');
    passed = true;
  } catch (e) {
    writeProbeRecord('bloat_threads', {
      'category': probeErrorCategory(e),
      if (e is StateError) 'detail': e.message,
    });
  } finally {
    await view?.shutdown();
    await parent?.shutdown();
    await threadSub?.cancel();
    await mainSub?.cancel();
    await rooms?.cancel();
    await notifications?.cancel();
    view?.dispose();
    parent?.dispose();
    writeProbeRecord('bloat_threads', {'passed': passed});
    if (!passed) exitCode = 1;
  }
}
