import 'dart:convert';
import 'dart:io';

import 'package:bloat/app/bloat_app.dart';
import 'package:bloat/app/glass_widgets.dart' show BloatDialog, BloatIconButton;
import 'package:bloat/app/mobile_shell.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/native_backend.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/media_backend.dart';
import 'package:bloat/features/search/cached_search_dialog.dart';
import 'package:flutter/services.dart';
import 'package:desktop_services/desktop_services.dart' as os;
import 'package:fold_layout/fold_layout.dart';
import 'package:bloat/platform/account_registry.dart';
import 'package:bloat/platform/session_vault.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets(
    'sign in, send encrypted messages and attachments, and catch up on missed messages without push',
    (tester) async {
      const port = int.fromEnvironment('BLOAT_IOS_FIXTURE_PORT');
      expect(
        port,
        greaterThan(0),
        reason: 'Start the simulator test with tool/test_ios_chat.dart',
      );
      final server = Uri.parse('http://127.0.0.1:$port');
      final client = HttpClient()..findProxy = (_) => 'DIRECT';
      final id = secureRandomHex(8);
      final password = secureRandomHex(24);
      final registry = AccountRegistry(namespace: 'bloat.ios.test.$id');
      final root = await Directory.systemTemp.createTemp('bloat-ios-account-');
      addTearDown(() => client.close(force: true));
      addTearDown(() async {
        for (final account in await registry.list()) {
          await registry.vaultForAccount(account.storeId).delete();
        }
        for (final archive in (await registry.listArchives([])).entries) {
          await registry
              .vaultForAccount(archive.storeId)
              .deleteArchivedStoreKey(archive.storeId);
        }
        if (await root.exists()) await root.delete(recursive: true);
      });
      // The server and its disposable accounts are removed by the host runner.
      Future<Map<String, dynamic>> request(
        String method,
        String path, {
        Map<String, Object?>? body,
        String? token,
        bool allowChallenge = false,
      }) async {
        final req = await client.openUrl(method, server.resolve(path));
        if (token != null) req.headers.set('Authorization', 'Bearer $token');
        if (body != null) {
          req.headers.contentType = ContentType.json;
          req.write(jsonEncode(body));
        }
        final response = await req.close();
        final data = jsonDecode(
          await utf8.decoder.bind(response).join(),
        ) as Map<String, dynamic>;
        if (response.statusCode >= 300 &&
            !(allowChallenge && response.statusCode == 401)) {
          throw StateError('Fixture returned HTTP ${response.statusCode}');
        }
        return data;
      }

      final auth = <String, Object?>{'type': 'm.login.dummy'};
      final user = {'username': 'ios$id', 'password': password, 'auth': auth};
      var registration = await request(
        'POST',
        '/_matrix/client/v3/register',
        body: user,
        allowChallenge: true,
      );
      if (registration['session'] case final String session) {
        auth['session'] = session;
        registration = await request(
          'POST',
          '/_matrix/client/v3/register',
          body: user,
        );
      }
      final token = registration['access_token'] as String;
      final created = await request(
        'POST',
        '/_matrix/client/v3/createRoom',
        token: token,
        body: {
          'name': 'iOS test room',
          'preset': 'private_chat',
          'initial_state': [
            {
              'type': 'm.room.encryption',
              'state_key': '',
              'content': {'algorithm': 'm.megolm.v1.aes-sha2'},
            },
          ],
        },
      );
      final room = Uri.encodeComponent(created['room_id'] as String);
      // Live sync and the spinner behind the recovery-key sheet can keep the
      // scheduler active. Wait for route transitions and assert visible state.
      Future<void> finishTransition() async {
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 550));
        await tester.pump();
      }

      Future<void> until(bool Function() condition, String description) async {
        final deadline = DateTime.now().add(const Duration(seconds: 40));
        while (!condition() && DateTime.now().isBefore(deadline)) {
          await tester.pump(const Duration(milliseconds: 100));
        }
        expect(condition(), isTrue, reason: description);
        debugPrint(description);
      }

      Future<void> tap(Finder target) async {
        await finishTransition();
        await tester.ensureVisible(target);
        await finishTransition();
        final ready = target.hitTestable();
        expect(ready, findsOneWidget);
        await tester.tap(ready);
      }

      final app = BloatApp(
        restoreSession: () async => null,
        loadArchives: () async => [],
        signIn: ({required homeserver, required username, required password}) =>
            NativeBackend.login(
              homeserver: homeserver,
              username: username,
              password: password,
              registry: registry,
              storageRoot: root.path,
            ),
      );
      await tester.pumpWidget(app);
      await until(
        () => find.byType(EditableText).evaluate().length >= 3,
        'Password sign-in form',
      );
      final fields = find.byType(EditableText);
      await tester.enterText(fields.at(0), server.toString());
      await tester.enterText(fields.at(1), 'ios$id');
      await tester.enterText(fields.at(2), password);
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await until(
        () => find.byType(MobileShell).evaluate().isNotEmpty,
        'Signed-in mobile shell',
      );
      await until(
        () => find.text('iOS test room').evaluate().isNotEmpty,
        'Room from SDK sync',
      );
      await tap(find.byIcon(CupertinoIcons.square_pencil));
      await finishTransition();
      expect(find.text('Direct message'), findsOneWidget);
      expect(find.text('Join a room'), findsOneWidget);
      expect(find.text('Create a room'), findsOneWidget);
      await tap(find.bySemanticsLabel('Cancel'));
      await finishTransition();
      await tap(find.text('iOS test room').first);
      final input = find.byKey(const ValueKey('message-input'));
      await until(() => input.evaluate().isNotEmpty, 'Room composer');
      // A fresh account must establish its signing identity before its first
      // encrypted send. Complete the same setup a person sees in the chat.
      final verify = find.text('Verify device…');
      await until(() => verify.evaluate().isNotEmpty, 'Device setup notice');
      await tap(verify);
      final setup = find.text('Set up encryption');
      await until(
        () => setup.evaluate().isNotEmpty,
        'Encryption setup in account settings',
      );
      await tester.ensureVisible(setup);
      await finishTransition();
      await tap(setup);
      final confirm = find.text('Confirm encryption setup');
      final keyDialog = find.text('Save your recovery key');
      await until(
        () => confirm.evaluate().isNotEmpty || keyDialog.evaluate().isNotEmpty,
        'Account setup challenge or recovery key',
      );
      if (confirm.evaluate().isNotEmpty) {
        await tester.enterText(find.byType(EditableText).last, password);
        await tester.testTextInput.receiveAction(TextInputAction.done);
      }
      await until(
        () => keyDialog.evaluate().isNotEmpty,
        'First-device recovery key',
      );
      final savedKey = find.text('I saved my recovery key');
      await tester.ensureVisible(savedKey);
      await tap(savedKey);
      await finishTransition();
      await tap(find.text('Done').last);
      await until(
        () => find.text('This device is verified').evaluate().isNotEmpty,
        'Cross-signed device',
      );
      // Back returns through the Settings index on compact layouts.
      for (
        var step = 0;
        step < 2 && input.hitTestable().evaluate().isEmpty;
        step++
      ) {
        await tap(find.bySemanticsLabel('Back').hitTestable());
        await finishTransition();
      }
      expect(input.hitTestable(), findsOneWidget);
      await tester.enterText(
        find.descendant(of: input, matching: fields),
        'Message from iOS',
      );
      await finishTransition();
      await tap(find.byKey(const ValueKey('send-message')));
      final owner = tester
          .widget<MobileShell>(find.byType(MobileShell))
          .controller;
      ChatMessage? sent() => owner.timeline.value.messages
          .where(
            (message) => message.isOwn && message.body == 'Message from iOS',
          )
          .firstOrNull;
      await until(() => sent() != null, 'Local SDK timeline echo');
      await until(
        () => sent()?.eventId != null && sent()?.status == SendStatus.sent,
        'Acknowledged SDK send',
      );
      final event = await request(
        'GET',
        '/_matrix/client/v3/rooms/$room/event/${Uri.encodeComponent(sent()!.eventId!)}',
        token: token,
      );
      expect(
        event['type'],
        'm.room.encrypted',
        reason: 'Wire event for this exact message',
      );
      await tap(find.bySemanticsLabel('Search room'));
      final query = find.byKey(const ValueKey('cached-search-query'));
      await until(() => query.evaluate().isNotEmpty, 'Room search opened');
      await tester.enterText(query, 'from iOS');
      final match = find.descendant(
        of: find.byType(CachedSearchDialog),
        matching: find.text('Message from iOS'),
      );
      await until(
        () => match.evaluate().isNotEmpty,
        'Indexed encrypted message found',
      );
      await tap(match);
      await until(
        () =>
            owner.selectedSearchResult.value?.eventId == sent()?.eventId &&
            find.text('Search result').hitTestable().evaluate().isNotEmpty,
        'Search highlighted the exact decrypted message in the room',
      );
      // Supply a selected file at the OS boundary. Everything after selection
      // uses the production composer, encrypted upload and server acknowledgement.
      const picker = MethodChannel('dev.slopbot.desktop_services/methods');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final contents = Uint8List.fromList(
        utf8.encode('Private iOS attachment'),
      );
      final attach = find.byWidgetPredicate(
        (widget) =>
            widget is BloatIconButton && widget.tooltip == 'Attach files',
      );
      var cancelled = true;
      messenger.setMockMethodCallHandler(picker, (call) async {
        if (call.method == 'files.pick') {
          if (cancelled) return [];
          return [
            {
              'id': 'fixture',
              'name': 'ios.txt',
              'mime': 'text/plain',
              'size': contents.length,
            },
          ];
        }
        if (call.method == 'files.read') return contents;
        if (call.method == 'files.closeRead') return null;
        throw MissingPluginException();
      });
      addTearDown(() => messenger.setMockMethodCallHandler(picker, null));
      const caption = 'Caption from iOS';
      final editor = find.descendant(of: input, matching: fields);
      await tester.enterText(editor, caption);
      await tap(attach);
      await tap(find.text('Browse Files'));
      await finishTransition();
      expect(tester.widget<EditableText>(editor).controller.text, caption);
      cancelled = false;
      await tap(attach);
      await tap(find.text('Browse Files'));
      await until(
        () => find.byKey(const ValueKey('staged-files')).evaluate().isNotEmpty,
        'Staged attachment',
      );
      await tap(find.byKey(const ValueKey('send-message')));
      ChatMessage? attachment() => owner.timeline.value.messages
          .where(
            (m) =>
                m.attachment?.name == 'ios.txt' &&
                m.eventId != null &&
                m.status == SendStatus.sent,
          )
          .firstOrNull;
      await until(
        () => attachment() != null,
        'Acknowledged encrypted attachment',
      );
      expect(attachment()!.body, caption);
      final mediaEvent = await request(
        'GET',
        '/_matrix/client/v3/rooms/$room/event/${Uri.encodeComponent(attachment()!.eventId!)}',
        token: token,
      );
      expect(mediaEvent['type'], 'm.room.encrypted');
      expect(
        await downloadMessageAttachment(
          owner.backend as MediaBackend,
          room,
          attachment()!,
        ),
        contents,
      );
      messenger.setMockMethodCallHandler(picker, null);
      final saved = await registry.list();
      expect(saved.single.userId, registration['user_id']);
      expect(
        await registry.vaultForAccount(saved.single.storeId).read(),
        isNotNull,
      );
      final clickedEvent = sent()!.eventId!;
      await owner.flushLocalStateChecked();
      await tester.pumpWidget(const SizedBox());
      await owner.dispose();

      Future<void> reopenApp() => tester.pumpWidget(
        BloatApp(
          restoreSession: () => NativeBackend.restore(
            vault: registry.vaultForAccount(saved.single.storeId),
            registry: registry,
            storageRoot: root.path,
          ),
          loadArchives: () async => [],
        ),
      );

      // A second Matrix device posts while the app's SDK session is closed.
      // Open the app normally and read the new message through foreground sync.
      const catchUpRoomName = 'While Bloat was closed';
      const catchUpText = 'This message arrived before reopening';
      final catchUpRoom = await request(
        'POST',
        '/_matrix/client/v3/createRoom',
        token: token,
        body: {'name': catchUpRoomName, 'preset': 'private_chat'},
      );
      final catchUpRoomId = Uri.encodeComponent(
        catchUpRoom['room_id'] as String,
      );
      await request(
        'PUT',
        '/_matrix/client/v3/rooms/$catchUpRoomId/send/m.room.message/catchup',
        token: token,
        body: {'msgtype': 'm.text', 'body': catchUpText},
      );
      await reopenApp();
      final newRoom = find.text(catchUpRoomName);
      await until(
        () => newRoom.evaluate().isNotEmpty,
        'New room after reopening',
      );
      await tap(newRoom.first);
      await until(
        () => find
            .descendant(
              of: find.byKey(const ValueKey('timeline-viewport')),
              matching: find.text(catchUpText, findRichText: true),
            )
            .evaluate()
            .isNotEmpty,
        'Missed message in the timeline after opening without a notification',
      );
      final pushers = await request(
        'GET',
        '/_matrix/client/v3/pushers',
        token: token,
      );
      expect(pushers['pushers'], isEmpty);
      final reopened = tester
          .widget<MobileShell>(find.byType(MobileShell))
          .controller;
      await reopened.flushLocalStateChecked();
      await tester.pumpWidget(const SizedBox());
      await reopened.dispose();

      const push = MethodChannel('dev.slopbot.bloat/mobile_push');
      var actionPending = true;
      messenger.setMockMethodCallHandler(push, (call) async {
        if (call.method == 'takeAction' && actionPending) {
          actionPending = false;
          return {
            'account': saved.single.storeId,
            'room': created['room_id'] as String,
            'event': clickedEvent,
          };
        }
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(push, null));
      await reopenApp();
      await until(
        () => find.text('iOS test room').evaluate().isNotEmpty,
        'Restore from Keychain',
      );
      await until(
        () =>
            input.evaluate().isNotEmpty &&
            tester
                    .widget<MobileShell>(find.byType(MobileShell))
                    .controller
                    .notificationEvent
                    .value ==
                clickedEvent,
        'Notification tap opened the restored conversation',
      );
      await until(
        () => find
            .text('Message from iOS', findRichText: true)
            .evaluate()
            .isNotEmpty,
        'Decrypted history after reopening the encrypted store',
      );
      final conversation = tester
          .widget<MobileShell>(find.byType(MobileShell))
          .controller;
      expect(conversation.timeline.value.isHistorical, isFalse);
      final generation = conversation.timelineGeneration;
      const followUp = 'Still live after the notification tap';
      await tester.enterText(
        find.descendant(of: input, matching: fields),
        followUp,
      );
      await finishTransition();
      await tap(find.byKey(const ValueKey('send-message')));
      await until(
        () => conversation.timeline.value.messages.any(
          (m) =>
              m.body == followUp &&
              m.eventId != null &&
              m.status == SendStatus.sent,
        ),
        'Live timeline delivered the next acknowledged message',
      );
      expect(conversation.timelineGeneration, generation);
      // The keyboard hides navigation and can change whether both panes fit.
      // Let the send finish, then dismiss the keyboard before choosing a route.
      await finishTransition();
      FocusManager.instance.primaryFocus?.unfocus();
      await finishTransition();
      final back = find.byKey(const ValueKey('back-to-chats')).hitTestable();
      final accountTab = find
          .byKey(const ValueKey('mobile-tab-Account'))
          .hitTestable();
      await until(
        () => accountTab.evaluate().isNotEmpty || back.evaluate().isNotEmpty,
        'Chat navigation available',
      );
      if (accountTab.evaluate().isEmpty) {
        await tester.tap(back);
        await until(
          () => accountTab.evaluate().isNotEmpty,
          'Account tab available',
        );
      }
      await tester.tap(accountTab);
      await finishTransition();
      await tap(find.text('Sign out'));
      await finishTransition();
      final dialog = find.byType(BloatDialog);
      final box = tester.getRect(dialog);
      final dialogContext = tester.element(dialog);
      final media = MediaQueryData.fromView(View.of(dialogContext));
      final display = Offset.zero & media.size;
      final visible = media.viewInsets.deflateRect(display);
      final safe = visible
          .intersect(media.viewPadding.deflateRect(display))
          .inflate(.5);
      final geometry = FoldLayoutScope.of(dialogContext);
      final obstacles = [...geometry.divisions, ...geometry.occlusions];
      expect(safe.intersect(box), box);
      expect(obstacles.any(box.overlaps), isFalse);
      final centered = Rect.fromCenter(
        center: visible.center,
        width: box.width,
        height: box.height,
      );
      if (geometry.divisions.isEmpty &&
          safe.intersect(centered) == centered &&
          !obstacles.any(centered.overlaps)) {
        expect((box.center - visible.center).distance, lessThan(.5));
      }
      await tap(find.text('Sign out').last);
      await until(
        () => find.byType(MobileShell).evaluate().isEmpty,
        'Signed out',
      );
      expect(await registry.list(), isEmpty);
    },
  );

  testWidgets('iOS system browser sessions can be cancelled', (tester) async {
    await tester.pumpWidget(
      const BloatApplication(home: CupertinoPageScaffold(child: SizedBox())),
    );
    await tester.pumpAndSettle();
    const services = os.DesktopServices();
    expect((await services.capabilities()).authentication, isTrue);
    const port = int.fromEnvironment('BLOAT_IOS_FIXTURE_PORT');
    final attempt = services.authentication.authenticate(
      url: Uri.parse('http://127.0.0.1:$port/'),
      callback: Uri.parse('dev.slopbot.bloat:/auth/callback'),
    );
    final cancelled = expectLater(
      attempt,
      throwsA(
        isA<os.DesktopException>().having(
          (error) => error.code,
          'code',
          os.DesktopErrorCode.cancelled,
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 350));
    await services.authentication.cancel();
    await cancelled.timeout(const Duration(seconds: 10));
  });
}
