import 'package:bloat/dev/fixture_credentials.dart';
import 'package:bloat/core/thread_backend.dart';
import 'package:bloat/core/message_actions_backend.dart';
import 'package:bloat/features/account/device_verification_notice.dart';

import '../test/support/glass_finders.dart';

import 'package:bloat/app/glass_widgets.dart';

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/foundation.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';
import 'package:bloat/app/desktop_shell.dart';
import 'package:bloat/app/bloat_app.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/native_backend.dart';
import 'package:bloat/features/timeline/irc_message_row.dart';
import 'package:bloat/features/media/image_viewer.dart';
import 'package:bloat/features/timeline/member_avatars.dart';
import 'package:bloat/features/timeline/username_column_handle.dart';
import 'package:bloat/platform/desktop_services.dart';
import 'package:bloat/platform/session_vault.dart';
import 'package:bloat/platform/desktop_shortcuts.dart';

// Real Matrix notification events; no changes to the user's OS permission,
// badge, notification preferences, or delivered alerts.
class RecordingDesktop extends DesktopServices {
  bool focused = true;
  final changes = StreamController<DesktopEvent>.broadcast();
  final calls = <(String, Map<String, dynamic>?)>[];
  @override
  Stream<DesktopEvent> get events => changes.stream;
  @override
  Future<bool> windowFocused() async => focused;
  @override
  Future<DesktopStatus> status() async => DesktopStatus(
    permission: 'authorized',
    focused: focused,
    preferences: const NotificationPreferences(enabled: true),
  );
  @override
  Future<T?> invoke<T>(String method, [Map<String, dynamic>? args]) async {
    calls.add((method, args));
    if (method == 'takeOpens') return <Object>[] as T;
    if (method == 'deliver') return true as T;
    return null;
  }
}

Future<void> main() async {
  WidgetController.hitTestWarningShouldBeFatal = true;
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  final config = await fixtureEnvironment();
  testWidgets(
    'real encrypted chat, restored workspace, reconnect, and room workflows',
    (tester) async {
      await const DesktopServices().invoke<void>('showWindow');
      final server = config['BLOAT_TEST_SERVER'];
      expect(
        server,
        isNotNull,
        reason: 'Run bash tool/test_matrix.sh desktop to create isolated accounts and server.',
      );
      expect(validFixtureServer(server!), isTrue);
      final run = config['BLOAT_TEST_RUN']!;
      final integrationRoot = Directory(
        '${(await getApplicationSupportDirectory()).path}/integration',
      );
      // SIGKILL bypasses tearDown. Clean only this fixture's prior run namespaces.
      if (await integrationRoot.exists()) {
        await for (final entry in integrationRoot.list()) {
          final oldRun = entry.uri.pathSegments
              .where((part) => part.isNotEmpty)
              .last;
          if (entry is! Directory ||
              oldRun == run ||
              !RegExp(r'^[a-f0-9]{16}$').hasMatch(oldRun)) {
            continue;
          }
          final accounts = Directory('${entry.path}/accounts');
          final ids = <String>[];
          if (await accounts.exists()) {
            await for (final account in accounts.list()) {
              final id = account.uri.pathSegments
                  .where((part) => part.isNotEmpty)
                  .last;
              if (RegExp(r'^[a-f0-9]{32}$').hasMatch(id)) ids.add(id);
            }
          }
          for (final user in ['alice', 'bob']) {
            final vault = SessionVault(
              namespace: 'bloat.integration.$oldRun.$user',
            );
            await vault.delete();
            for (final id in ids) {
              await vault.deleteArchivedStoreKey(id);
            }
          }
          await entry.delete(recursive: true);
        }
      }
      final root =
          '${(await getApplicationSupportDirectory()).path}/integration/$run';
      await Directory(root).create(recursive: true);
      final aliceVault = SessionVault(
        namespace: 'bloat.integration.$run.alice',
      );
      final bobVault = SessionVault(namespace: 'bloat.integration.$run.bob');
      final desktop = RecordingDesktop();
      NativeBackend? alice, bob;
      StreamSubscription<RoomListUpdate>? bobRooms;
      StreamSubscription<TimelineBatch>? bobTimeline;
      var bobOnline = false;
      var received = <ChatMessage>[];
      Future<void> network(bool online) async {
        final client = HttpClient();
        try {
          final request = await client.postUrl(
            Uri.parse('$server/__bloat_test__/network'),
          );
          request.headers.set(
            'X-Bloat-Test-Control',
            config['BLOAT_TEST_CONTROL']!,
          );
          request.headers.contentType = ContentType.json;
          final body = jsonEncode({'online': online});
          request.contentLength = utf8.encode(body).length;
          request.write(body);
          final response = await request.close();
          expect(response.statusCode, 200);
          await response.drain<void>();
        } finally {
          client.close(force: true);
        }
      }

      Future<Map<String, dynamic>> roomFixture(String kind) async {
        final client = HttpClient();
        try {
          final request = await client.postUrl(
            Uri.parse('$server/__bloat_test__/room'),
          );
          request.headers.set(
            'X-Bloat-Test-Control',
            config['BLOAT_TEST_CONTROL']!,
          );
          request.headers.contentType = ContentType.json;
          final body = jsonEncode({'kind': kind});
          request.contentLength = utf8.encode(body).length;
          request.write(body);
          final response = await request.close();
          expect(response.statusCode, 200);
          return jsonDecode(await utf8.decoder.bind(response).join())
              as Map<String, dynamic>;
        } finally {
          client.close(force: true);
        }
      }

      Future<void> until(bool Function() check, String description) async {
        final end = DateTime.now().add(const Duration(seconds: 60));
        while (!check() && DateTime.now().isBefore(end)) {
          await tester.pump(const Duration(milliseconds: 100));
        }
        expect(check(), isTrue, reason: description);
      }

      Future<void> cleanUpFixture() async {
        debugPrint('Local fixture cleanup: restore network');
        await network(true).timeout(const Duration(seconds: 10));
        final shells = find.byType(DesktopShell).evaluate();
        final controller = shells.isEmpty
            ? null
            : (shells.first.widget as DesktopShell).controller;
        // Match the app's logout order. Detaching first starts an unawaited
        // controller shutdown, which can race logout's native session request.
        for (final (backend, vault) in [(alice, aliceVault), (bob, bobVault)]) {
          if (backend != null) {
            debugPrint('Local fixture cleanup: sign out disposable account');
            await backend.logout().timeout(const Duration(seconds: 15));
            await vault.deleteArchivedStoreKey(backend.notificationAccountId);
          }
          await vault.delete();
        }
        debugPrint('Local fixture cleanup: detach UI');
        await tester
            .pumpWidget(const SizedBox.shrink())
            .timeout(const Duration(seconds: 10));
        debugPrint('Local fixture cleanup: close controller');
        await controller?.dispose().timeout(const Duration(seconds: 15));
        // Rust stream cancellation completes after its owner stops. Shut down
        // the peer before awaiting cancellation of its unchanged timeline.
        debugPrint('Local fixture cleanup: close peer streams');
        await bobTimeline?.cancel().timeout(const Duration(seconds: 10));
        await bobRooms?.cancel().timeout(const Duration(seconds: 10));
        await desktop.changes.close();
        await Directory(root).delete(recursive: true);
      }

      Future<void>? cleanup;
      Future<void> cleanUpOnce() => cleanup ??= cleanUpFixture();
      addTearDown(cleanUpOnce);
      for (var attempt = 0; attempt < 3; attempt++) {
        await expectLater(
          NativeBackend.login(
            homeserver: server,
            username: 'alice',
            password: 'deliberately-invalid-fixture-password',
            vault: aliceVault,
            storageRoot: root,
          ),
          throwsA(
            isA<ChatFailure>().having(
              (error) => error.kind,
              'kind',
              ChatFailureKind.authentication,
            ),
          ),
        );
      }
      final failedStores = Directory('$root/accounts');
      if (Platform.isWindows) {
        // A store Windows still holds open is removed in the background,
        // retried after 1, 2, 4 and 8 seconds, so that the sharing violation
        // cannot stall or replace the sign-in error (as in remediation_test).
        final waited = Stopwatch()..start();
        while ((await failedStores.list().toList()).isNotEmpty &&
            waited.elapsed < const Duration(seconds: 20)) {
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
      }
      expect(
        await failedStores.list().toList(),
        isEmpty,
        reason: 'Rejected credentials must not leave orphaned stores.',
      );
      alice = await NativeBackend.login(
        homeserver: server,
        username: 'alice',
        password: config['BLOAT_TEST_PASSWORD']!,
        vault: aliceVault,
        storageRoot: root,
      );
      final accountForMissingStore = (await aliceVault.read())!;
      final missingId = secureRandomHex(16);
      final missingVault = SessionVault(
        namespace: 'bloat.integration.$run.missing',
      );
      try {
        await missingVault.write(
          StoredAccount(
            storeId: missingId,
            storeSecret: accountForMissingStore.storeSecret,
            homeserver: accountForMissingStore.homeserver,
            userId: accountForMissingStore.userId,
            deviceId: accountForMissingStore.deviceId,
            sessionJson: accountForMissingStore.sessionJson,
          ),
        );
        await expectLater(
          NativeBackend.restore(vault: missingVault, storageRoot: root),
          throwsA(
            isA<ChatFailure>().having(
              (error) => error.kind,
              'kind',
              ChatFailureKind.storage,
            ),
          ),
        );
        expect(await Directory('$root/accounts/$missingId').exists(), isFalse);
      } finally {
        await missingVault.delete();
        await missingVault.deleteArchivedStoreKey(missingId);
      }
      bob = await NativeBackend.login(
        homeserver: config['BLOAT_TEST_UPSTREAM']!,
        username: 'bob',
        password: config['BLOAT_TEST_PASSWORD']!,
        vault: bobVault,
        storageRoot: root,
      );
      bobRooms = bob.watchRooms().listen(
        (update) => bobOnline = update.status == ConnectionStatus.online,
      );
      await tester.pumpWidget(
        BloatApp(
          key: const ValueKey('first-launch'),
          initialBackend: alice,
          desktopServices: desktop,
        ),
      );
      await until(
        () =>
            bobOnline &&
            find.text('Bloat local development').evaluate().isNotEmpty,
        'the local room list',
      );
      await alice.recoverKeys(config['BLOAT_TEST_ALICE_RECOVERY']!);
      await bob.recoverKeys(config['BLOAT_TEST_BOB_RECOVERY']!);
      // The fixture restores recovery directly, outside the account dialog.
      // Refresh its notice as closing that dialog does before comparing geometry.
      await tester
          .state<DeviceVerificationNoticeState>(
            find.byType(DeviceVerificationNotice),
          )
          .refresh();
      await tester.pump();
      expect(
        find.byKey(const ValueKey('device-verification-notice')),
        findsNothing,
      );
      final roomId = config['BLOAT_TEST_ROOM']!;
      bobTimeline = bob
          .watchTimeline(roomId, 1)
          .listen((batch) => received = batch.messages);
      await tester.tap(find.text('Bloat local development').first);
      final input = find.byKey(const ValueKey('message-input'));
      final divider = find.byKey(const ValueKey('username-column-resize'));
      await until(
        () => input.evaluate().isNotEmpty && divider.evaluate().isNotEmpty,
        'an encrypted timeline',
      );
      await tester.enterText(input, 'Hello @bo');
      await until(
        () => find
            .byKey(const ValueKey('mention-@bob:bloat.local'))
            .evaluate()
            .isNotEmpty,
        'native member completion',
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      expect(
        tester.widget<BloatTextField>(input).controller!.text,
        'Hello @bob:bloat.local ',
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await until(
        () => received.any((m) => m.body == 'Hello @bob:bloat.local '),
        'encrypted mention delivery',
      );
      await tester.tap(findGlassTooltip('Room details'));
      await tester.pumpAndSettle();
      final membersRow = find.byKey(const ValueKey('room-info-members'));
      await tester.ensureVisible(membersRow);
      await tester.tap(membersRow);
      await until(
        () =>
            find.byKey(const ValueKey('member-search')).evaluate().isNotEmpty &&
            find.text('@bob:bloat.local').evaluate().isNotEmpty,
        'native room member directory',
      );
      expect(
        find.byKey(const ValueKey('invite-member-submit')),
        findsOneWidget,
      );
      await tester.tap(findGlassTooltip('Close sidebar').last);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('member-search')), findsNothing);
      // Exercise production FFI media bytes independently of snapshot lists.
      final fileBytes = Uint8List.fromList(
        List.generate(200000, (i) => i % 251),
      );
      await alice.sendAttachment(
        roomId,
        'Fixture file.bin',
        'application/octet-stream',
        fileBytes,
      );
      await until(
        () => received.any(
          (m) => m.body == 'Fixture file.bin' && m.status == SendStatus.sent,
        ),
        'encrypted attachment on the peer',
      );
      final peerFile = received.firstWhere((m) => m.body == 'Fixture file.bin');
      expect(peerFile.attachment?.encrypted, isTrue);
      expect(
        listEquals(
          await bob.downloadAttachment(roomId, peerFile.id),
          fileBytes,
        ),
        isTrue,
      );
      final png = base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGNgZGL+DwABFAEG1rmmRQAAAABJRU5ErkJggg==',
      );
      await bob.setProfileAvatar('image/png', png);
      await bob.sendAttachment(roomId, 'Fixture image.png', 'image/png', png);
      final preview = find.byWidgetPredicate(
        (w) => w is Image && w.semanticLabel == 'View image: Fixture image.png',
      );
      await until(
        () => preview.evaluate().isNotEmpty,
        'automatic inline image preview',
      );
      expect(tester.widget<Image>(preview).width, 256);
      final senderPhotos = find.descendant(
        of: find.byWidgetPredicate(
          (w) => w is MemberAvatar && w.user == bob!.userId,
        ),
        matching: find.byType(Image),
      );
      await until(
        () => senderPhotos.evaluate().isNotEmpty,
        'authenticated sender avatar',
      );

      await until(
        () => received.any(
          (m) => m.body == 'Fixture image.png' && m.eventId != null,
        ),
        'acknowledged encrypted image target on the sending device',
      );
      final imageEvent = received.firstWhere(
        (message) =>
            message.body == 'Fixture image.png' && message.eventId != null,
      );
      await bob.replyMessage(
        roomId,
        imageEvent.id,
        'Replying to the fixture photo',
      );
      final quotedThumbnail = find.descendant(
        of: find.byWidgetPredicate(
          (w) =>
              w is MessageRow &&
              w.message.body == 'Replying to the fixture photo',
        ),
        matching: preview,
      );
      await until(
        () => quotedThumbnail.evaluate().isNotEmpty,
        'encrypted image thumbnail inside the reply',
      );
      expect(tester.widget<Image>(quotedThumbnail).width, 96);
      final imageController = tester
          .widget<DesktopShell>(find.byType(DesktopShell))
          .controller;
      final beforeImage = imageController.timelineGeneration;
      await tester.ensureVisible(quotedThumbnail);
      await tester.tap(quotedThumbnail);
      await until(
        () => find.byType(ImageViewer).evaluate().isNotEmpty,
        'open encrypted original directly from the quote',
      );
      expect(
        tester.widget<ImageViewer>(find.byType(ImageViewer)).bytes,
        orderedEquals(png),
      );
      await tester.tap(findGlassTooltip('Close image'));
      await tester.pumpAndSettle();
      expect(imageController.timelineGeneration, beforeImage);
      final originalPhoto = imageController.timeline.value.messages.firstWhere(
        (m) => m.eventId == imageEvent.eventId,
      );
      imageController.beginReply(roomId, originalPhoto);
      await until(
        () => find
            .descendant(
              of: find.byKey(const ValueKey('composer-context')),
              matching: preview,
            )
            .evaluate()
            .isNotEmpty,
        'image thumbnail while composing a reply',
      );
      imageController.cancelComposition(roomId);
      await tester.pumpAndSettle();

      const draft = 'An encrypted draft surviving the next launch';
      await tester.tap(input);
      await tester.pump();
      await tester.enterText(input, draft);
      expect(
        tester.widget<BloatTextField>(input).controller!.text,
        draft,
        reason: 'The native editor accepts draft input after modal focus.',
      );
      await tester.drag(divider, const Offset(47, 0));
      await tester.pump();
      final width = tester.widget<UsernameColumnHandle>(divider).width;
      final firstController = tester
          .widget<DesktopShell>(find.byType(DesktopShell))
          .controller;
      expect(
        firstController.draftFor(roomId),
        draft,
        reason: 'Typed draft reaches the controller after closing members.',
      );
      const historyPrefix = 'Timeline restoration fixture ';
      for (var i = 0; i < 60; i++) {
        await alice.sendText(roomId, '$historyPrefix$i');
      }
      await until(() {
        final history = firstController.timeline.value.messages.where(
          (message) => message.body.startsWith(historyPrefix),
        );
        return history.length == 60 &&
            history.every(
              (message) =>
                  message.status == SendStatus.sent && message.eventId != null,
            );
      }, 'acknowledged encrypted history for viewport restoration');
      final scroll = tester.state<ScrollableState>(
        find
            .descendant(
              of: find.byKey(const ValueKey('timeline-viewport')),
              matching: find.byType(Scrollable),
            )
            .first,
      );
      scroll.position.jumpTo(450);
      await until(
        () => firstController.workspace.scrollAnchors[roomId] != null,
        'a saved message anchor while reading history',
      );
      final savedAnchor = firstController.workspace.scrollAnchors[roomId]!;
      final anchoredMessage = firstController.timeline.value.messages
          .singleWhere((message) => message.eventId == savedAnchor.eventId);
      final anchorY = tester
          .getTopLeft(
            find.byKey(ValueKey('message-body-${anchoredMessage.id}')),
          )
          .dy;
      expect(
        firstController.draftFor(roomId),
        draft,
        reason: 'Incoming history retains the draft.',
      );
      await firstController.flushLocalState();
      Future<List<String>> storedHistory(
        NativeBackend account, {
        bool oldestFirst = false,
      }) async {
        final page = await account
            .searchCachedMessages(
              historyPrefix,
              roomId: roomId,
              oldestFirst: oldestFirst,
            )
            .firstWhere((v) => v.complete);
        return page.results.map((result) => result.eventId).toList();
      }

      final indexedBeforeRestore = await storedHistory(alice);
      expect(indexedBeforeRestore, isNotEmpty);
      expect(
        await storedHistory(alice, oldestFirst: true),
        indexedBeforeRestore.reversed.toList(),
      );
      final linkedRoom = await alice.resolveMessageLink(
        'https://matrix.to/#/${Uri.encodeComponent(roomId)}',
      );
      expect(linkedRoom.roomId, roomId);
      expect(linkedRoom.eventId, isNull);
      final historicalEvent = indexedBeforeRestore.last;
      final linkedEvent = await alice.resolveMessageLink(
        'matrix:roomid/${Uri.encodeComponent(roomId.substring(1))}/e/${Uri.encodeComponent(historicalEvent.substring(1))}?via=remote.test',
      );
      expect(linkedEvent.roomId, roomId);
      expect(linkedEvent.eventId, historicalEvent);
      final storeId = alice.notificationAccountId,
          saved = await aliceVault.read();
      expect(
        await File('$root/accounts/$storeId/workspace.v1.enc').readAsString(),
        isNot(contains(draft)),
      );
      await tester.pumpWidget(const SizedBox.shrink());
      await firstController.dispose();
      alice = await NativeBackend.restore(vault: aliceVault, storageRoot: root);
      expect(alice!.notificationAccountId, storeId);
      expect(await storedHistory(alice), containsAll(indexedBeforeRestore));
      expect(
        alice.initialWorkspace.drafts[roomId],
        draft,
        reason: 'Encrypted workspace restores the draft.',
      );
      expect((await aliceVault.read())!.deviceId, saved!.deviceId);
      expect(
        Uri.parse((await aliceVault.read())!.homeserver).port,
        Uri.parse(server).port,
        reason: 'Restored HTTP requests must still use the fault proxy.',
      );
      await tester.pumpWidget(
        BloatApp(
          key: const ValueKey('second-launch'),
          initialBackend: alice,
          desktopServices: desktop,
        ),
      );
      await until(
        () => input.evaluate().isNotEmpty,
        'selected-room restoration',
      );
      expect(tester.widget<BloatTextField>(input).controller!.text, draft);
      await until(
        () => divider.evaluate().isNotEmpty,
        'restored timeline layout',
      );
      expect(tester.widget<UsernameColumnHandle>(divider).width, width);
      await until(() {
        final restoredController = tester
            .widget<DesktopShell>(find.byType(DesktopShell))
            .controller;
        final restored = restoredController.timeline.value.messages
            .where((message) => message.eventId == savedAnchor.eventId)
            .firstOrNull;
        if (restored == null) return false;
        final body = find.byKey(ValueKey('message-body-${restored.id}'));
        return body.evaluate().isNotEmpty &&
            (tester.getTopLeft(body).dy - anchorY).abs() < .5;
      }, 'the same visible encrypted message after session restoration');
      await until(
        () => find.text('Latest messages').evaluate().isNotEmpty,
        'navigation from the restored history position',
      );
      await tester.tap(find.text('Latest messages'));
      await until(
        () => tester
            .widget<DesktopShell>(find.byType(DesktopShell))
            .controller
            .viewAtLiveEnd
            .value,
        'return from the restored anchor to the live end',
      );
      await tester.tap(input);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await until(
        () => received.any((message) => message.body == draft),
        'encrypted keyboard delivery',
      );
      expect(received.where((message) => message.body == draft).length, 1);
      final controller = tester
          .widget<DesktopShell>(find.byType(DesktopShell))
          .controller;
      final sentId = received
          .singleWhere((message) => message.body == draft)
          .eventId!;
      await bob.advanceReadState(roomId, sentId, sentId, true);
      await until(
        () => controller.timeline.value.messages.any(
          (message) =>
              message.eventId == sentId &&
              message.readers.any((reader) => reader.userId == bob!.userId),
        ),
        'live public read receipt in the encrypted timeline',
      );
      final marker = find.byKey(ValueKey('read-receipts-$sentId'));
      await until(
        () => marker.evaluate().isNotEmpty,
        'reader avatar on the exact message',
      );
      await tester.tap(marker);
      await until(
        () => find.text('Read up to this message').evaluate().isNotEmpty,
        'reader details',
      );
      expect(
        find.descendant(
          of: find.byType(BloatDialog),
          matching: find.text(bob.userId),
        ),
        findsOneWidget,
      );
      await tester.tap(find.text('Done'));
      await tester.pumpAndSettle();
      await controller.flushLocalState();
      expect(controller.workspace.drafts, isEmpty);
      await until(
        () => controller.viewAtLiveEnd.value,
        'a laid-out live timeline',
      );
      await bob.sendText(roomId, 'A reply while the conversation is visible');
      await until(
        () => controller.timeline.value.messages.any(
          (message) =>
              message.body == 'A reply while the conversation is visible',
        ),
        'decrypted peer reply',
      );
      await tester.pump(const Duration(seconds: 1));
      final activeEvent = controller.timeline.value.messages
          .firstWhere(
            (m) => m.body == 'A reply while the conversation is visible',
          )
          .eventId!;
      final replyMarker = find.byKey(ValueKey('read-receipts-$activeEvent'));
      await until(
        () {
          final bobReceipts = controller.timeline.value.messages.where(
            (m) => m.readers.any((reader) => reader.userId == bob!.userId),
          );
          return bobReceipts.length == 1 &&
              bobReceipts.single.eventId == activeEvent &&
              replyMarker.evaluate().isNotEmpty &&
              marker.evaluate().isEmpty;
        },
        'reader avatar moves from the earlier message to the reader’s own reply',
      );
      expect(find.byKey(ValueKey('first-unread-$activeEvent')), findsNothing);
      expect(desktop.calls.where((call) => call.$1 == 'deliver'), isEmpty);
      await until(
        () => desktop.calls.any((call) => call.$1 == 'clearEvents'),
        'viewed-event notification cleanup',
      );
      desktop.focused = false;
      desktop.changes.add(const DesktopFocusChanged(false));
      await tester.pump();
      await bob.sendText(roomId, 'A reply while Bloat is in the background');
      await until(
        () => desktop.calls.any((call) => call.$1 == 'deliver'),
        'background Matrix notification',
      );
      expect(
        desktop.calls.lastWhere((call) => call.$1 == 'deliver').$2!['room'],
        roomId,
      );
      final backgroundEvent = desktop.calls
          .lastWhere((call) => call.$1 == 'deliver')
          .$2!['event'];
      await until(
        () =>
            controller.rooms.value
                .singleWhere((r) => r.id == roomId)
                .unreadCount >
            0,
        'room badge for the background notification',
      );
      desktop.focused = true;
      desktop.changes.add(const DesktopFocusChanged(true));
      await until(
        () => controller.reads.locallyViewed(roomId, backgroundEvent as String),
        'reading the background message on manual window focus',
      );
      expect(
        find.byKey(ValueKey('first-unread-$backgroundEvent')),
        findsOneWidget,
      );
      await network(false);
      await until(
        () => controller.connection.value == ConnectionStatus.reconnecting,
        'visible offline status',
      );
      const offline = 'Queued from the real composer while offline';
      await tester.enterText(input, offline);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await until(
        () => controller.timeline.value.messages.any(
          (message) => message.body == offline,
        ),
        'durable local echo',
      );
      await until(
        () => find.text('New messages').evaluate().isEmpty,
        'queuing a reply dismisses the divider before reconnecting',
      );
      desktop.focused = false;
      desktop.changes.add(const DesktopFocusChanged(false));
      await tester.pump();
      await network(true);
      await until(
        () => controller.connection.value == ConnectionStatus.online,
        'sync recovery',
      );
      await until(
        () => received.any((message) => message.body == offline),
        'queued encrypted delivery after reconnect',
      );
      expect(received.where((message) => message.body == offline).length, 1);

      // Exercise the real GUI through the manual ABI and encrypted SDK queue.
      Future<void> actionMenu(ChatMessage message) async {
        await tester.pumpAndSettle();
        final body = find.byKey(ValueKey('message-body-${message.id}'));
        if (body.evaluate().isEmpty) {
          final messages = controller.timeline.value.messages;
          final target = messages.indexWhere((m) => m.id == message.id);
          expect(target, greaterThanOrEqualTo(0));
          final mounted = tester
              .widgetList<MessageRow>(find.byType(MessageRow))
              .map((row) => messages.indexWhere((m) => m.id == row.message.id))
              .where((index) => index >= 0)
              .toList();
          expect(mounted, isNotEmpty);
          final oldest = mounted.reduce((a, b) => a < b ? a : b);
          final scrollable = find
              .descendant(
                of: find.byKey(const ValueKey('timeline-viewport')),
                matching: find.byType(Scrollable),
              )
              .first;
          await tester.scrollUntilVisible(
            body,
            target < oldest ? 160 : -160,
            scrollable: scrollable,
            maxScrolls: 100,
          );
        }
        await tester.ensureVisible(body);
        await tester.pump(const Duration(milliseconds: 100));
        await tester.tap(body, buttons: kSecondaryMouseButton);
        await tester.pump(const Duration(milliseconds: 250));
        expect(find.text('Copy text'), findsOneWidget);
        expect(controller.conversationObscured.value, isTrue);
      }

      await until(
        () => controller.timeline.value.messages.any(
          (m) => m.body == offline && m.canRedact,
        ),
        'remote echo with message action capabilities',
      );
      var original = controller.timeline.value.messages.firstWhere(
        (m) => m.body == offline,
      );
      final originalEvent = original.eventId;
      await tester.enterText(input, 'Keep the main-room draft across threads');
      final mainGeneration = controller.timelineGeneration;
      await actionMenu(original);
      await tester.tap(find.text('Reply in thread'));
      await until(
        () =>
            controller.threadPanel.value != null &&
            !controller.threadPanel.value!.timeline.value.loading,
        'SDK thread side panel through the message menu',
      );
      final thread = controller.threadPanel.value!;
      expect(thread.timeline.value.threadRootId, originalEvent);
      expect(controller.timeline.value.isThread, isFalse);
      expect(controller.timelineGeneration, mainGeneration);
      final panel = find.byKey(const ValueKey('thread-panel'));
      final threadInput = find.descendant(of: panel, matching: input);
      await tester.tap(threadInput);
      await tester.enterText(
        threadInput,
        'A thread reply through the macOS composer',
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await until(() {
        final reply = thread.timeline.value.messages
            .where((m) => m.body == 'A thread reply through the macOS composer')
            .singleOrNull;
        return reply != null &&
            find
                .descendant(
                  of: panel,
                  matching: find.byKey(ValueKey('message-body-${reply.id}')),
                )
                .hitTestable()
                .evaluate()
                .isNotEmpty;
      }, 'own reply visible in the original open thread pane');
      var peerThreadReceived = false, peerThreadOpened = false;
      final peerThread = await bob.createTimelineView();
      final peerThreadStream = (peerThread as ThreadBackend)
          .watchThread(roomId, 1, originalEvent!)
          .listen((batch) {
            peerThreadOpened = true;
            peerThreadReceived = batch.messages.any(
              (m) =>
                  m.body == 'A thread reply through the macOS composer' &&
                  m.threadRootId == originalEvent,
            );
          });
      await until(() => peerThreadOpened, 'peer thread timeline opened');
      await peerThread.loadEarlier(1);
      await until(
        () => peerThreadReceived,
        'encrypted thread delivery on the other client',
      );
      await peerThread.closeTimeline(1);
      await peerThreadStream.cancel();
      await peerThread.shutdown();
      expect(
        controller.timeline.value.messages.any(
          (m) => m.body == 'A thread reply through the macOS composer',
        ),
        isFalse,
      );
      // A second starting message remains in the room after its only thread
      // reply is removed. It must not leave a second thread in the directory.
      const emptyOriginal = 'Original of a now empty thread';
      await bob.sendText(roomId, emptyOriginal);
      await until(
        () => received.any((m) => m.body == emptyOriginal && m.eventId != null),
        'empty thread original delivered',
      );
      final emptyRoot = received
          .singleWhere((m) => m.body == emptyOriginal)
          .eventId!;
      final emptyView = await bob.createTimelineView();
      var emptyOpened = false;
      List<ChatMessage> emptyMessages = [];
      final emptyStream = (emptyView as ThreadBackend)
          .watchThread(roomId, 1, emptyRoot)
          .listen((batch) {
            emptyOpened = true;
            emptyMessages = batch.messages;
          });
      try {
        await until(() => emptyOpened, 'second thread view opened');
        await (emptyView as ThreadBackend).sendThreadText(
          roomId,
          emptyRoot,
          'Remove the only reply',
        );
        await until(
          () => emptyMessages.any(
            (m) =>
                m.body == 'Remove the only reply' &&
                m.eventId != null &&
                m.canRedact,
          ),
          'only reply delivered',
        );
        final reply = emptyMessages.singleWhere(
          (m) => m.body == 'Remove the only reply',
        );
        await (emptyView as MessageActionsBackend).redactMessage(
          roomId,
          reply.id,
        );
        await until(
          () => !emptyMessages.any(
            (m) => m.eventId == reply.eventId && m.kind != MessageKind.redacted,
          ),
          'only reply redacted',
        );
        final deadline = DateTime.now().add(const Duration(seconds: 45));
        var emptyGone = false;
        while (DateTime.now().isBefore(deadline)) {
          final page = await (controller.backend as ThreadOverviewBackend)
              .listThreads(roomId);
          emptyGone = !page.items.any(
            (item) => item.root.eventId == emptyRoot && item.replyCount > 0,
          );
          if (emptyGone) break;
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
        expect(
          emptyGone,
          isTrue,
          reason:
              'The server no longer reports a live reply for the extra root.',
        );
      } finally {
        await emptyView.closeTimeline(1);
        await emptyStream.cancel();
        await emptyView.shutdown();
      }
      await tester.tap(findGlassTooltip('Threads'));
      await until(
        () => find
            .byKey(ValueKey('thread-summary-$originalEvent'))
            .evaluate()
            .isNotEmpty,
        'SDK thread directory with an encrypted root preview',
      );
      await until(
        () => find
            .byKey(ValueKey('thread-summary-$emptyRoot'))
            .evaluate()
            .isEmpty,
        'empty thread absent from the sidebar',
      );
      final summaries = find.byWidgetPredicate(
        (widget) =>
            widget.key is ValueKey<String> &&
            (widget.key! as ValueKey<String>).value.startsWith(
              'thread-summary-',
            ),
      );
      expect(summaries, findsOneWidget);
      expect(thread.visibility.value.messages, isEmpty);
      debugPrint('BLOAT_THREAD_OVERVIEW_CAPTURE_READY $pid');
      await Future<void>.delayed(const Duration(seconds: 1));
      await tester.tap(find.byKey(ValueKey('thread-summary-$originalEvent')));
      await until(
        () => threadInput.evaluate().isNotEmpty,
        'return from overview to existing thread',
      );
      await bob.sendText(roomId, 'The room stays live beside its thread');
      await until(
        () => controller.timeline.value.messages.any(
          (m) => m.body == 'The room stays live beside its thread',
        ),
        'concurrent live room timeline while the thread remains open',
      );
      expect(
        thread.timeline.value.messages.any(
          (m) => m.body == 'The room stays live beside its thread',
        ),
        isFalse,
      );
      // The sandboxed app cannot spawn screen-capture helpers. The parent
      // fixture captures only this PID's synthetic chat window on this marker.
      debugPrint('BLOAT_THREAD_CAPTURE_READY $pid');
      await Future<void>.delayed(const Duration(seconds: 1));
      await tester.enterText(threadInput, 'Keep this independent thread draft');
      await tester.tap(findGlassTooltip('Close sidebar'));
      await until(
        () => controller.threadPanel.value == null && panel.evaluate().isEmpty,
        'close side panel without replacing the room',
      );
      expect(controller.timelineGeneration, mainGeneration);
      expect(
        tester.widget<BloatTextField>(input).controller!.text,
        'Keep the main-room draft across threads',
      );
      original = controller.timeline.value.messages.firstWhere(
        (m) => m.eventId == originalEvent,
      );
      await actionMenu(original);
      await tester.tap(find.textContaining('View thread').first);
      await until(
        () =>
            controller.threadPanel.value != null &&
            !controller.threadPanel.value!.timeline.value.loading,
        'reopened thread side panel',
      );
      expect(
        tester.widget<BloatTextField>(threadInput).controller!.text,
        'Keep this independent thread draft',
      );
      // A reopened thread can publish its cached root before the SDK delivers
      // the replies; on slower hosts the first batch has only the root.
      await until(
        () => controller.threadPanel.value!.timeline.value.messages.any(
          (m) => m.body == 'A thread reply through the macOS composer',
        ),
        'own reply in the reopened thread',
      );
      final replyEvent = controller.threadPanel.value!.timeline.value.messages
          .firstWhere(
            (m) => m.body == 'A thread reply through the macOS composer',
          )
          .eventId!;
      await tester.tap(findGlassTooltip('Close sidebar'));
      await until(
        () => controller.threadPanel.value == null && panel.evaluate().isEmpty,
        'restored main timeline',
      );
      await controller.openThread(
        controller.selection.value!,
        originalEvent,
        eventId: replyEvent,
      );
      await until(
        () =>
            controller.threadPanel.value?.timeline.value.isHistorical == true &&
            threadInput.hitTestable().evaluate().isNotEmpty,
        'thread opened at a specific reply',
      );
      await network(false);
      const queuedThread = 'Offline reply from a historical thread';
      await tester.enterText(threadInput, queuedThread);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      final sentPane = controller.threadPanel.value!;
      await until(() {
        final row = sentPane.timeline.value.messages
            .where((m) => m.body == queuedThread)
            .singleOrNull;
        return !sentPane.timeline.value.isHistorical &&
            row != null &&
            row.status == SendStatus.pending &&
            find
                .descendant(
                  of: panel,
                  matching: find.byKey(ValueKey('message-body-${row.id}')),
                )
                .hitTestable()
                .evaluate()
                .isNotEmpty;
      }, 'queued reply visible in the same pane before reconnecting');
      await network(true);
      await until(() {
        final row = sentPane.timeline.value.messages
            .where((m) => m.body == queuedThread)
            .singleOrNull;
        return row?.eventId != null &&
            row?.threadRootId == originalEvent &&
            row?.status == SendStatus.sent;
      }, 'queued thread reply reconciled once');
      expect(controller.timelineGeneration, mainGeneration);
      await controller.closeThread();
      await until(
        () => panel.evaluate().isEmpty,
        'thread panel dismissed after reconnect',
      );
      original = controller.timeline.value.messages.firstWhere(
        (m) => m.eventId == originalEvent,
      );

      await tester.enterText(input, 'Keep my ordinary draft');
      await actionMenu(original);
      await tester.tap(find.text('Edit message'));
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.text('Editing your message'), findsOneWidget);
      const edited = 'Edited through the actual macOS composer';
      await tester.enterText(input, edited);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await until(
        () => received.any(
          (m) => m.eventId == originalEvent && m.body == edited && m.edited,
        ),
        'encrypted edit on the second client',
      );
      await until(
        () => controller.compositionFor(roomId) == null,
        'completed edit leaves edit mode',
      );
      expect(
        tester.widget<BloatTextField>(input).controller!.text,
        'Keep my ordinary draft',
      );
      original = controller.timeline.value.messages.firstWhere(
        (m) => m.eventId == originalEvent,
      );
      await actionMenu(original);
      await tester.tap(find.text('Reply'));
      await tester.pump(const Duration(milliseconds: 250));
      const replyBody = 'A real encrypted reply from the macOS UI';
      await tester.enterText(input, replyBody);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await until(
        () => received.any(
          (m) =>
              m.body == replyBody &&
              m.reply?.eventId == originalEvent &&
              m.reply?.body == edited,
        ),
        'encrypted reply with edited target preview',
      );
      await actionMenu(original);
      await tester.tap(find.bySemanticsLabel('Choose emoji…'));
      final emojiSearch = find.byWidgetPredicate(
        (w) => w is BloatTextField && w.label == 'Search emoji',
      );
      await until(
        () => emojiSearch.evaluate().isNotEmpty,
        'open reaction picker',
      );
      await tester.enterText(emojiSearch, 'woman astronaut medium-dark');
      final chosenEmoji = find.byKey(const ValueKey('👩🏾‍🚀'));
      await until(
        () => chosenEmoji.evaluate().isNotEmpty,
        'filtered emoji variant',
      );
      await tester.tap(chosenEmoji);
      await until(
        () => received.any(
          (m) =>
              m.eventId == originalEvent &&
              m.reactions.any(
                (r) => r.key == '👩🏾‍🚀' && r.count == 1 && !r.selected,
              ),
        ),
        'GUI reaction reaches the second client',
      );
      await until(
        () => find
            .byKey(ValueKey('reaction-${original.id}-👩🏾‍🚀'))
            .evaluate()
            .isNotEmpty,
        'selected reaction chip',
      );
      final chip = find.byKey(ValueKey('reaction-${original.id}-👩🏾‍🚀'));
      await tester.ensureVisible(chip);
      await tester.pump(const Duration(milliseconds: 100));
      await tester.tap(chip);
      await until(
        () => received.any(
          (m) => m.eventId == originalEvent && m.reactions.isEmpty,
        ),
        'clicking the chip removes the own reaction',
      );
      // Exercise the one-click reaction row separately from the picker.
      // The runner also checks the number of requests sent to the server.
      await actionMenu(original);
      await tester.tap(find.bySemanticsLabel('React with thumbs up'));
      await until(
        () => received.any(
          (m) =>
              m.eventId == originalEvent &&
              m.reactions.singleOrNull?.key == '👍' &&
              m.reactions.single.count == 1 &&
              !m.reactions.single.selected,
        ),
        'one thumbs up reaches the second client',
      );
      original = controller.timeline.value.messages.firstWhere(
        (m) => m.eventId == originalEvent,
      );
      await actionMenu(original);
      await tester.ensureVisible(find.text('Remove message'));
      await tester.pump(const Duration(milliseconds: 100));
      await tester.tap(find.text('Remove message'));
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.text('Remove your message?'), findsOneWidget);
      await tester.tap(find.widgetWithText(BloatButton, 'Remove message'));
      await until(
        () =>
            received.any(
              (m) =>
                  m.eventId == originalEvent && m.kind == MessageKind.redacted,
            ) &&
            received.any(
              (m) => m.body == replyBody && m.reply?.body == 'Message removed',
            ),
        'removal also updates the existing reply preview',
      );
      await tester.pumpAndSettle();
      expect(controller.compositionFor(roomId), isNull);

      await network(false);
      await until(
        () => controller.connection.value == ConnectionStatus.reconnecting,
        'offline cancellation setup',
      );
      const cancelledBody = 'Cancel this offline send from its menu';
      await tester.tap(input);
      await tester.enterText(input, cancelledBody);
      await tester.pump();
      final send = find.byKey(const ValueKey('send-message'));
      expect(tester.widget<BloatIconButton>(send).onPressed, isNotNull);
      await tester.tap(send);
      await until(
        () => controller.timeline.value.messages.any(
          (m) => m.body == cancelledBody,
        ),
        'queued message available for cancellation',
      );
      final cancelled = controller.timeline.value.messages.firstWhere(
        (m) => m.body == cancelledBody,
      );
      expect(cancelled.transactionId, isNotNull);
      expect(cancelled.eventId, isNull);
      expect(received.where((m) => m.body == cancelledBody), isEmpty);
      await tester.pumpAndSettle();
      final latest = find.text('Latest messages');
      if (latest.evaluate().isNotEmpty) {
        await tester.tap(latest);
        await tester.pumpAndSettle();
      }
      await actionMenu(cancelled);
      await tester.tap(find.text('Cancel send'));
      await until(
        () => controller.timeline.value.messages.every(
          (m) => m.body != cancelledBody,
        ),
        'SDK cancels its durable queued send',
      );
      // Row removal is optimistic. Wait for the SDK cancellation to finish
      // before restoring the network and checking its durable queue outcome.
      await until(
        () => !controller.messageRequests.value.contains(
          '$roomId|${cancelled.transactionId}',
        ),
        'SDK cancellation acknowledged before reconnect',
      );
      await network(true);
      await until(
        () => controller.connection.value == ConnectionStatus.online,
        'reconnect after cancellation',
      );
      expect(received.where((m) => m.body == cancelledBody), isEmpty);

      // Room membership and DM workflows run through the actual Flutter forms.
      final declined = (await roomFixture('invitation'))['room'] as String;
      await until(
        () =>
            find.byKey(ValueKey('invitation-$declined')).evaluate().isNotEmpty,
        'incoming invitation',
      );
      await tester.tap(find.byKey(ValueKey('invitation-$declined')));
      await tester.pump();
      expect(find.text('@bob:bloat.local'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('decline-invitation')));
      await until(
        () => controller.invitations.value.every(
          (invite) => invite.id != declined,
        ),
        'declined invitation removal',
      );
      final dm = (await bob.startDirectMessage('@alice:bloat.local')).room!;
      expect(dm.encrypted, isTrue);
      await until(
        () => find.byKey(ValueKey('invitation-${dm.id}')).evaluate().isNotEmpty,
        'direct-message invitation',
      );
      await tester.tap(find.byKey(ValueKey('invitation-${dm.id}')));
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('accept-invitation')));
      await until(
        () => controller.selection.value?.id == dm.id,
        'accepted direct-message room',
      );
      expect(controller.selection.value!.encrypted, isTrue);
      await tester.tap(find.byKey(const ValueKey('new-conversation')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('New direct message…'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('room-target')),
        '@bob:bloat.local',
      );
      await tester.tap(find.byKey(const ValueKey('room-submit')));
      await until(
        () => find.byKey(const ValueKey('room-target')).evaluate().isEmpty,
        'existing encrypted DM opened',
      );
      expect(controller.selection.value!.id, dm.id);
      expect(
        controller.rooms.value.where((room) => room.id == dm.id).length,
        1,
      );
      await bob.closeTimeline(1);
      await bobTimeline.cancel();
      received = [];
      bobTimeline = bob
          .watchTimeline(dm.id, 2)
          .listen((batch) => received = batch.messages);
      await tester.enterText(input, 'A message in the accepted encrypted DM');
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await until(
        () => received.any(
          (message) => message.body == 'A message in the accepted encrypted DM',
        ),
        'encrypted DM delivery',
      );
      await tester.enterText(input, 'Discard only after confirmed leave');
      await tester.tap(findGlassTooltip('Room details'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('leave-room')));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(BloatButton, 'Leave room'));
      await until(
        () =>
            controller.selection.value == null &&
            controller.rooms.value.every((room) => room.id != dm.id),
        'left DM removed and timeline closed',
      );
      await until(
        () => find.byKey(const ValueKey('leave-room')).evaluate().isEmpty,
        'leave dialog closed',
      );
      expect(controller.draftFor(dm.id), isEmpty);
      expect(controller.workspace.selectedRoomId, isNull);
      expect(controller.conversationObscured.value, isFalse);
      final public = await roomFixture('public');
      await tester.tap(find.byKey(const ValueKey('new-conversation')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Join a room…'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('room-target')),
        'https://untrusted.invalid/room',
      );
      await tester.tap(find.byKey(const ValueKey('room-submit')));
      await until(
        () => find
            .byKey(const ValueKey('room-entry-error'))
            .evaluate()
            .isNotEmpty,
        'invalid room input error',
      );
      expect(
        tester
            .widget<BloatTextFormField>(
              find.byKey(const ValueKey('room-target')),
            )
            .controller!
            .text,
        'https://untrusted.invalid/room',
      );
      await tester.pumpAndSettle();
      final permalink =
          'https://matrix.to/#/${Uri.encodeComponent(public['alias'] as String)}?via=bloat.local';
      // Disabling the form during a request closes the native input connection.
      // Re-focus as a user would; enterText caches the same EditableTextState.
      await tester.tap(find.byKey(const ValueKey('room-target')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('room-target')),
        permalink,
      );
      expect(
        tester
            .widget<BloatTextFormField>(
              find.byKey(const ValueKey('room-target')),
            )
            .controller!
            .text,
        permalink,
      );
      expect(
        tester
            .widget<BloatButton>(find.byKey(const ValueKey('room-submit')))
            .onPressed,
        isNotNull,
      );
      await tester.tap(find.byKey(const ValueKey('room-submit')));
      await tester.pump();
      await until(
        () =>
            controller.selection.value?.id == public['room'] ||
            find
                .byKey(const ValueKey('room-entry-error'))
                .evaluate()
                .isNotEmpty,
        'public room join result',
      );
      final joinErrors = find.byKey(const ValueKey('room-entry-error'));
      expect(
        joinErrors,
        findsNothing,
        reason: joinErrors.evaluate().isEmpty
            ? null
            : tester.widget<Text>(joinErrors).data,
      );
      expect(controller.selection.value?.id, public['room']);
      await until(
        () => find.byKey(const ValueKey('room-target')).evaluate().isEmpty,
        'join dialog closed',
      );
      expect(controller.selection.value!.encrypted, isFalse);
      final oldRoom = controller.rooms.value.firstWhere((r) => r.id == roomId);
      // The newly joined room has no older unread gaps from the offline,
      // thread, or moderation scenarios above.
      final notificationRoom = controller.selection.value!.id;
      desktop.focused = true;
      desktop.changes.add(const DesktopFocusChanged(true));
      await bob.sendText(
        notificationRoom,
        'Last message before leaving this conversation',
      );
      await until(() {
        final event = controller.timeline.value.messages
            .where(
              (m) => m.body == 'Last message before leaving this conversation',
            )
            .firstOrNull
            ?.eventId;
        return event != null &&
            controller.reads.locallyViewed(notificationRoom, event) &&
            controller.selection.value!.unreadCount == 0;
      }, 'the preceding peer message was viewed and the room is read');
      await controller.selectRoom(oldRoom);
      await bob.sendText(notificationRoom, 'Unread in the other conversation');
      final closedRoomBadge = find.descendant(
        of: find.byKey(ValueKey('room-$notificationRoom')),
        matching: find.text('1'),
      );
      await until(
        () => closedRoomBadge.hitTestable().evaluate().isNotEmpty,
        'a new unread badge on a previously read, closed room',
      );
      expect(controller.selection.value!.id, roomId);
      desktop.focused = false;
      desktop.changes.add(const DesktopFocusChanged(false));
      await tester.pump();
      final history = await roomFixture('history');
      final historyRoom = history['room'] as String;
      final targetEvent = history['event'] as String;
      await until(
        () => controller.rooms.value.any((r) => r.id == historyRoom),
        'historical room sync',
      );
      final historySelection = controller.rooms.value.firstWhere(
        (r) => r.id == historyRoom,
      );
      await controller.openThread(oldRoom, originalEvent);
      await until(
        () =>
            controller.threadPanel.value?.timeline.value.threadRootId ==
            originalEvent,
        'encrypted thread active before switching rooms',
      );
      await until(
        () => threadInput.hitTestable().evaluate().isNotEmpty,
        'thread composer ready',
      );
      await until(
        () => controller.threadPanel.value!.timeline.value.messages.any(
          (m) => m.eventId == replyEvent,
        ),
        'reply present in the encrypted thread window before departure',
      );
      const roomSwitchDraft = 'Keep this draft while visiting another room';
      await tester.enterText(threadInput, roomSwitchDraft);
      await controller.selectRoom(historySelection);
      expect(controller.threadSidebarOpen.value, isFalse);
      expect(
        controller
            .cachedMessages(oldRoom.id, originalEvent, focus: replyEvent)
            ?.any((m) => m.eventId == replyEvent),
        isTrue,
      );
      expect(controller.conversationCache.estimatedBytes, greaterThan(0));
      await controller.selectRoom(oldRoom);
      await until(
        () =>
            controller.threadPanel.value?.timeline.value.messages.any(
              (message) => message.eventId == replyEvent,
            ) ==
            true,
        'same encrypted thread restored after visiting another room',
      );
      expect(controller.threadTargetRoot.value, originalEvent);
      expect(
        tester.widget<BloatTextField>(threadInput).controller!.text,
        roomSwitchDraft,
      );
      await controller.selectRoom(historySelection);
      await until(
        () =>
            !controller.timeline.value.loading &&
            controller.timeline.value.messages.isNotEmpty,
        'live navigation room',
      );
      while (controller.timeline.value.canLoadEarlier &&
          controller.timeline.value.messages.length < 500) {
        await controller.loadEarlier();
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(controller.timeline.value.messages.length, 500);
      expect(
        controller.timeline.value.messages.any((m) => m.eventId == targetEvent),
        isFalse,
      );
      await controller.openMessageLink(
        'https://matrix.to/#/$historyRoom/$targetEvent',
      );
      await until(
        () => controller.timeline.value.messages.any(
          (m) => m.eventId == targetEvent,
        ),
        'encrypted event context outside live window',
      );
      await tester.pumpAndSettle();
      const query = 'Encrypted historical jump target';
      final historicalTarget = controller.timeline.value.messages.singleWhere(
        (m) => m.eventId == targetEvent,
      );
      expect(historicalTarget.body, query);
      final targetFinder = find.byKey(ValueKey('target-message-$targetEvent'));
      expect(targetFinder, findsOneWidget);
      final targetRect = tester.getRect(targetFinder);
      final historyViewport = tester.getRect(
        find.byKey(const ValueKey('timeline-viewport')),
      );
      expect(targetRect.center.dy, closeTo(historyViewport.center.dy, 2));
      expect(controller.viewAtLiveEnd.value, isFalse);
      expect(controller.timeline.value.messages.length, lessThanOrEqualTo(500));
      final contextCount = controller.timeline.value.messages.length;
      await controller.loadNewer();
      await until(
        () => controller.timeline.value.messages.length > contextCount,
        'newer event context through FFI',
      );
      await controller.loadEarlier();
      await tester.pumpAndSettle();
      expect(controller.timeline.value.messages.length, lessThanOrEqualTo(500));
      await tester.tap(find.text('Latest messages').first);
      await until(
        () =>
            !controller.timeline.value.loading &&
            !controller.timeline.value.isHistorical,
        'return to live after historical jump',
      );
      expect(
        controller.timeline.value.messages.length,
        500,
        reason:
            'Returning to a warm live timeline must retain its loaded history.',
      );
      // The target is in encrypted storage but outside the 500-row live pane.
      // Exercise the real toolbar, result button, SDK lookup and painted row.
      expect(
        controller.timeline.value.messages.any((m) => m.eventId == targetEvent),
        isFalse,
      );
      await network(false);
      await tester.tap(
        findGlassTooltip('Search messages (${desktopShortcutLabel('F')})'),
      );
      final searchInput = find.byKey(const ValueKey('cached-search-query'));
      await until(
        () => searchInput.evaluate().isNotEmpty,
        'search dialog open',
      );
      final searchTimer = Stopwatch()..start();
      await tester.enterText(searchInput, query);
      final hit = find.byWidgetPredicate((widget) {
        final key = widget.key;
        return key is ValueKey<String> &&
            key.value.endsWith('/$historyRoom/$targetEvent');
      });
      await until(
        () => hit.evaluate().isNotEmpty,
        'offline encrypted search result',
      );
      searchTimer.stop();
      final navigationTimer = Stopwatch()..start();
      await tester.tap(hit);
      final selectedLabel = find.descendant(
        of: targetFinder,
        matching: find.text('Search result'),
      );
      await until(
        () =>
            controller.timeline.value.focusEventId == targetEvent &&
            selectedLabel.evaluate().isNotEmpty &&
            searchInput.evaluate().isEmpty,
        'clicked offline search result highlighted',
      );
      await until(() {
        final content = find.byKey(const ValueKey('timeline-content'));
        if (content.evaluate().isEmpty ||
            tester.widget<Opacity>(content).opacity != 1) {
          return false;
        }
        final viewport = tester.getRect(
          find.byKey(const ValueKey('timeline-viewport')),
        );
        return targetFinder.evaluate().isNotEmpty &&
            viewport.contains(tester.getRect(targetFinder).center);
      }, 'the selected encrypted message is painted in the viewport');
      navigationTimer.stop();
      final timing = jsonEncode({
        'queryToResultMs': searchTimer.elapsedMilliseconds,
        'clickToVisibleMs': navigationTimer.elapsedMilliseconds,
        'retainedBeforeRestore': indexedBeforeRestore.length,
      });
      debugPrint('BLOAT_OFFLINE_SEARCH_TIMES $timing');
      expect(controller.selection.value?.id, historyRoom);
      await tester.tap(findGlassTooltip('Clear search highlight'));
      await until(
        () => selectedLabel.evaluate().isEmpty,
        'search highlight dismissed',
      );
      expect(controller.timeline.value.focusEventId, targetEvent);
      await network(true);
      expect(tester.takeException(), isNull);
      // Complete fixture logout before reporting integration success. The
      // runner may request native app exit as soon as the test body completes.
      await cleanUpOnce();
    },
    timeout: const Timeout(Duration(minutes: 10)),
  );
}
