import 'dart:convert';
import 'dart:io';

import 'package:bloat/app/bloat_app.dart';
import 'package:bloat/app/mobile_shell.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/native_backend.dart';
import 'package:bloat/platform/account_registry.dart';
import 'package:bloat/platform/session_vault.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

/// Runs on an Android emulator or device against a disposable homeserver whose
/// loopback port is forwarded with `adb reverse tcp:PORT tcp:PORT`. The
/// accounts are created here, in RAM; the host removes the server afterwards.
///
/// Run it through tool/android_integration_test.dart, which grants the
/// notification permission once Bloat is installed. On Android 13 and later
/// Bloat otherwise asks for it when the restored account resumes, and the
/// system prompt over the room stops the read receipt this test checks.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  // The Rust TLS verifier asks Android's trust store about certificates. It
  // only works once bloat_matrix's plugin has given it the Java VM. Discovery
  // stops before any credentials are sent: a host with a valid certificate but
  // no Matrix API fails after HTTPS succeeds, and a self-signed one fails the
  // certificate check itself. Needs internet access from the device.
  testWidgets('platform TLS verification accepts and rejects certificates', (
    tester,
  ) async {
    final root = await Directory.systemTemp.createTemp('bloat-android-tls-');
    addTearDown(() => root.delete(recursive: true));
    final registry = AccountRegistry(
      namespace: 'bloat.android.tls.${secureRandomHex(8)}',
    );
    Future<ChatFailure> discover(String homeserver) async {
      try {
        await NativeBackend.login(
          homeserver: homeserver,
          username: 'nobody',
          password: 'not-sent',
          registry: registry,
          storageRoot: root.path,
        );
      } on ChatFailure catch (failure) {
        debugPrint('$homeserver: ${failure.message}');
        return failure;
      }
      fail('$homeserver unexpectedly signed in');
    }

    final valid = await discover('https://example.com');
    expect(valid.message, contains('valid Matrix homeserver'));
    expect(valid.retryable, isFalse);
    final selfSigned = await discover('https://self-signed.badssl.com');
    expect(selfSigned.message, contains('Check your connection'));
    expect(selfSigned.retryable, isTrue);
    expect(await registry.list(), isEmpty);
  });

  testWidgets(
    'sign in, send encrypted messages, restore from Keystore and send read markers',
    (tester) async {
      const port = int.fromEnvironment('BLOAT_ANDROID_FIXTURE_PORT');
      expect(
        port,
        greaterThan(0),
        reason: 'Pass --dart-define=BLOAT_ANDROID_FIXTURE_PORT and adb reverse',
      );
      final server = Uri.parse('http://127.0.0.1:$port');
      final client = HttpClient()..findProxy = (_) => 'DIRECT';
      final id = secureRandomHex(8);
      final password = secureRandomHex(24);
      final registry = AccountRegistry(namespace: 'bloat.android.test.$id');
      final root = await Directory.systemTemp.createTemp(
        'bloat-android-account-',
      );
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

      Future<Map<String, dynamic>> register(String username) async {
        final auth = <String, Object?>{'type': 'm.login.dummy'};
        final user = {'username': username, 'password': password, 'auth': auth};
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
        return registration;
      }

      // The person using the app, through another of their devices, and a
      // second person who writes to them while the app is closed.
      final registration = await register('android$id');
      final token = registration['access_token'] as String;
      final peer = await register('peer$id');
      final peerToken = peer['access_token'] as String;
      final created = await request(
        'POST',
        '/_matrix/client/v3/createRoom',
        token: token,
        body: {
          'name': 'Android test room',
          'preset': 'private_chat',
          'invite': [peer['user_id']],
          'initial_state': [
            {
              'type': 'm.room.encryption',
              'state_key': '',
              'content': {'algorithm': 'm.megolm.v1.aes-sha2'},
            },
          ],
        },
      );
      final roomId = created['room_id'] as String;
      final room = Uri.encodeComponent(roomId);
      await request(
        'POST',
        '/_matrix/client/v3/join/$room',
        token: peerToken,
        body: const {},
      );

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

      // The on-device test binding never receives the platform's lifecycle
      // state (lifecycleState stays null), so deliver the resumed state that
      // Android's Flutter embedding sends to a foreground app. Read focus on
      // Android follows it.
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpWidget(
        BloatApp(
          restoreSession: () async => null,
          loadArchives: () async => [],
          signIn:
              ({required homeserver, required username, required password}) =>
                  NativeBackend.login(
                    homeserver: homeserver,
                    username: username,
                    password: password,
                    registry: registry,
                    storageRoot: root.path,
                  ),
        ),
      );
      await until(
        () => find.byType(EditableText).evaluate().length >= 3,
        'Password sign-in form',
      );
      final fields = find.byType(EditableText);
      await tester.enterText(fields.at(0), server.toString());
      await tester.enterText(fields.at(1), 'android$id');
      await tester.enterText(fields.at(2), password);
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await until(
        () => find.byType(MobileShell).evaluate().isNotEmpty,
        'Signed-in mobile shell',
      );
      await until(
        () => find.text('Android test room').evaluate().isNotEmpty,
        'Room from SDK sync',
      );
      await tap(find.text('Android test room').first);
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
        'Message from Android',
      );
      await finishTransition();
      await tap(find.byKey(const ValueKey('send-message')));
      final owner = tester
          .widget<MobileShell>(find.byType(MobileShell))
          .controller;
      ChatMessage? sent() => owner.timeline.value.messages
          .where(
            (message) =>
                message.isOwn && message.body == 'Message from Android',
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

      // The account and its store secret are in the Keystore-backed store.
      final saved = await registry.list();
      expect(saved.single.userId, registration['user_id']);
      expect(
        await registry.vaultForAccount(saved.single.storeId).read(),
        isNotNull,
      );
      await owner.flushLocalStateChecked();
      await tester.pumpWidget(const SizedBox());
      await owner.dispose();

      // The peer writes while the app's SDK session is closed.
      const missed = 'Written while Bloat was closed';
      final peerEvent = await request(
        'PUT',
        '/_matrix/client/v3/rooms/$room/send/m.room.message/missed',
        token: peerToken,
        body: {'msgtype': 'm.text', 'body': missed},
      );
      final missedEventId = peerEvent['event_id'] as String;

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
        () => find.text('Android test room').evaluate().isNotEmpty,
        'Restore from the Keystore-backed store',
      );
      await tap(find.text('Android test room').first);
      await until(
        () => find
            .descendant(
              of: find.byKey(const ValueKey('timeline-viewport')),
              matching: find.text(missed, findRichText: true),
            )
            .evaluate()
            .isNotEmpty,
        'Missed message in the timeline after reopening',
      );
      await until(
        () => find
            .text('Message from Android', findRichText: true)
            .evaluate()
            .isNotEmpty,
        'Decrypted history after reopening the encrypted store',
      );

      // Read focus follows the app lifecycle on Android, so viewing the room
      // in the foreground sends a read receipt for the peer's message. Bloat
      // always sends a private receipt, which only the user's own devices
      // see, so check from the user's other device.
      var receipted = false;
      final deadline = DateTime.now().add(const Duration(seconds: 40));
      while (!receipted && DateTime.now().isBefore(deadline)) {
        await tester.pump(const Duration(milliseconds: 500));
        final sync = await request(
          'GET',
          '/_matrix/client/v3/sync?timeout=0',
          token: token,
        );
        final ephemeral =
            ((sync['rooms']?['join'] as Map?)?[roomId]?['ephemeral']?['events']
                as List?) ??
            const [];
        receipted = ephemeral.any(
          (e) =>
              e is Map &&
              e['type'] == 'm.receipt' &&
              ((e['content'] as Map?)?[missedEventId] as Map?)?.entries.any(
                    (byType) =>
                        (byType.key == 'm.read.private' ||
                            byType.key == 'm.read') &&
                        byType.value is Map &&
                        (byType.value as Map).containsKey(
                          registration['user_id'],
                        ),
                  ) ==
                  true,
        );
      }
      expect(receipted, isTrue, reason: 'Read receipt for the missed message');
      debugPrint('Read receipt from the restored session');

      final reopened = tester
          .widget<MobileShell>(find.byType(MobileShell))
          .controller;
      await reopened.flushLocalStateChecked();
      await tester.pumpWidget(const SizedBox());
      await reopened.dispose();
    },
  );
}
