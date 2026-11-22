import 'dart:convert';
import 'dart:io';

import 'package:bloat/app/bloat_app.dart';
import 'package:bloat/app/mobile_shell.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/native_backend.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/platform/account_registry.dart';
import 'package:bloat/platform/session_vault.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets(
    'sign in, open a room, and send through the encrypted Matrix queue',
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
      await tap(find.text('Cancel'));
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
      await tap(find.text('Done').first);
      await finishTransition();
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
      final saved = await registry.list();
      expect(saved.single.userId, registration['user_id']);
      expect(
        await registry.vaultForAccount(saved.single.storeId).read(),
        isNotNull,
      );
      await owner.flushLocalStateChecked();
      await tester.pumpWidget(const SizedBox());
      await owner.dispose();
      await tester.pumpWidget(
        BloatApp(
          restoreSession: () => NativeBackend.restore(
            vault: registry.vaultForAccount(saved.single.storeId),
            registry: registry,
            storageRoot: root.path,
          ),
          loadArchives: () async => [],
        ),
      );
      await until(
        () => find.text('iOS test room').evaluate().isNotEmpty,
        'Restore from Keychain',
      );
      await tap(find.text('iOS test room').first);
      await until(
        () => find
            .text('Message from iOS', findRichText: true)
            .evaluate()
            .isNotEmpty,
        'Decrypted history after reopening the encrypted store',
      );
      // Exercise the ordinary sign-out path, which also removes the test session.
      final back = find.byKey(const ValueKey('back-to-chats'));
      if (back.evaluate().isNotEmpty) await tap(back);
      await finishTransition();
      await tap(find.text('Account'));
      await finishTransition();
      await tap(find.text('Sign out'));
      await finishTransition();
      await tap(find.text('Sign out').last);
      await until(
        () => find.byType(MobileShell).evaluate().isEmpty,
        'Signed out',
      );
      expect(await registry.list(), isEmpty);
    },
  );
}
