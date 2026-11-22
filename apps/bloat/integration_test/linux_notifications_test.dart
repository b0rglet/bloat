// Real Linux notification delivery through the whole application: encrypted
// Matrix messages from a peer, Bloat's notification policy, the desktop_services
// plugin and a freedesktop notification server on a private session bus.
//
// The server is tool/test_linux_app_notifications.dart's recording fixture,
// started by D-Bus activation. The test reads exactly what Bloat sent it, clicks
// cards through the fixture, minimizes and activates the window with xdotool,
// and kills the server to check that Bloat starts it again. Run only through
// that tool, on a disposable X11 display with a window manager.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bloat/app/bloat_app.dart';
import 'package:bloat/app/desktop_shell.dart';
import 'package:bloat/core/account_backend.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/native_backend.dart';
import 'package:bloat/dev/fixture_credentials.dart';
import 'package:bloat/platform/desktop_services.dart';
import 'package:bloat/platform/session_vault.dart';
import 'package:flutter/widgets.dart' show SizedBox;
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;
  // Linux only, through tool/test_linux_app_notifications.dart.
  const timeout = Timeout(Duration(minutes: 10));
  testWidgets(
    'real Linux notifications reach the desktop and route clicks',
    (tester) async {
      final config = await fixtureEnvironment();
      expect(config['BLOAT_LINUX_NOTIFICATION_ACCEPTANCE'], '1');
      final server = config['BLOAT_TEST_SERVER']!;
      expect(server.startsWith('http://127.0.0.1:'), isTrue);
      final record = File(config['BLOAT_NOTIFICATION_RECORD']!);
      final room = config['BLOAT_TEST_ROOM']!;
      final other = config['BLOAT_TEST_OTHER_ROOM']!;
      const desktop = DesktopServices();
      final run = config['BLOAT_TEST_RUN']!;
      final root =
          '${(await getApplicationSupportDirectory()).path}/linux-notifications/$run';
      final vault = SessionVault(namespace: 'bloat.linux-notifications.$run');
      NativeBackend? backend;
      ChatController? controller;
      StreamSubscription<IncomingMessageNotification>? incoming;
      final notices = <IncomingMessageNotification>[];
      final report = <String, Object>{'completed': false, 'platform': 'Linux'};

      Future<Map<String, dynamic>> control(Map<String, Object> value) async {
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
          final bytes = utf8.encode(jsonEncode(value));
          request.contentLength = bytes.length;
          request.add(bytes);
          final response = await request.close();
          expect(response.statusCode, 200);
          return jsonDecode(await utf8.decoder.bind(response).join())
              as Map<String, dynamic>;
        } finally {
          client.close(force: true);
        }
      }

      Future<void> until(
        FutureOr<bool> Function() check,
        String reason, {
        int seconds = 30,
      }) async {
        final deadline = DateTime.now().add(Duration(seconds: seconds));
        while (!await check() && DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
        expect(await check(), isTrue, reason: reason);
      }

      // What the notification server received, one JSON object per call.
      List<Map<String, dynamic>> calls() => record.existsSync()
          ? record
                .readAsLinesSync()
                .where((line) => line.isNotEmpty)
                .map((line) => jsonDecode(line) as Map<String, dynamic>)
                .toList()
          : [];
      List<Map<String, dynamic>> cards() =>
          calls().where((call) => call.containsKey('notify')).toList();
      // Cards the server still shows, keyed by server process and ID.
      List<Map<String, dynamic>> visible([List<Map<String, dynamic>>? events]) {
        final active = <(int, int), Map<String, dynamic>>{};
        for (final call in events ?? calls()) {
          final pid = call['pid'] as int;
          if (call['notify'] case final int id) active[(pid, id)] = call;
          if (call['close'] case final int id) active.remove((pid, id));
        }
        return active.values.toList();
      }

      Future<String> xdotool(List<String> arguments) async {
        final result = await Process.run('xdotool', arguments);
        expect(result.exitCode, 0, reason: 'xdotool ${arguments.first}');
        return (result.stdout as String).trim();
      }

      Future<String> gdbus(List<String> arguments) async {
        final result = await Process.run('gdbus', [
          'call',
          '--session',
          ...arguments,
        ]);
        expect(result.exitCode, 0, reason: '${result.stderr}');
        return (result.stdout as String).trim();
      }

      late final String window;
      Future<void> focus(bool bloat) async {
        if (bloat) {
          await xdotool(['windowactivate', '--sync', window]);
        } else {
          await xdotool(['windowminimize', '--sync', window]);
        }
        await until(
          () async => (await desktop.status()).focused == bloat,
          'native window focus=$bloat',
        );
      }

      Future<void> send({bool other = false, int count = 1}) async {
        final before = notices.length;
        await control({'kind': 'send', 'other': other, 'count': count});
        await until(
          () => notices.length >= before + count,
          'SDK encrypted incoming notification event',
        );
        await Future<void>.delayed(const Duration(seconds: 1));
      }

      try {
        backend = await NativeBackend.login(
          homeserver: server,
          username: 'alice',
          password: config['BLOAT_TEST_PASSWORD']!,
          vault: vault,
          storageRoot: root,
        );
        incoming = backend.watchNotifications().listen(notices.add);
        await tester.pumpWidget(BloatApp(initialBackend: backend));
        await desktop.invoke<void>('showWindow');
        await until(
          () => find.byType(DesktopShell).evaluate().isNotEmpty,
          'desktop shell',
        );
        // The shell is rebuilt as the account starts; use the current one.
        DesktopShell current() =>
            tester.widget<DesktopShell>(find.byType(DesktopShell));
        final shell = current();
        final chat = controller = shell.controller;
        await until(
          () =>
              chat.rooms.value.length >= 2 &&
              chat.connection.value == ConnectionStatus.online,
          'joined encrypted rooms',
        );
        await backend.recoverKeys(config['BLOAT_TEST_ALICE_RECOVERY']!);
        final target = chat.rooms.value.firstWhere((r) => r.id == room);
        await chat.selectRoom(target);
        await until(
          () => !chat.timeline.value.loading,
          'active encrypted conversation',
        );
        window = (await xdotool([
          'search',
          '--onlyvisible',
          '--pid',
          '$pid',
          '--name',
          r'^Bloat$',
        ])).split('\n').first;
        await until(
          () async => (await desktop.status()).authorized,
          'the activated notification server is available',
        );
        // The bus started the server for Bloat; nothing has been posted yet.
        expect(
          await gdbus([
            '--dest',
            'org.freedesktop.DBus',
            '--object-path',
            '/org/freedesktop/DBus',
            '--method',
            'org.freedesktop.DBus.NameHasOwner',
            'org.freedesktop.Notifications',
          ]),
          contains('true'),
        );
        expect(cards(), isEmpty);
        report['server_activated'] = true;

        await focus(true);
        await until(
          () =>
              chat.selection.value?.id == room &&
              chat.viewAtLiveEnd.value &&
              !chat.conversationObscured.value,
          'the focused room has painted its live timeline',
        );
        await send();
        expect(cards(), isEmpty);
        report['focused_conversation_suppressed'] = true;

        await focus(false);
        await send();
        await until(() => cards().isNotEmpty, 'background delivery');
        var card = cards().last;
        expect(card['title'], 'Bloat');
        expect(card['body'], 'New message');
        expect(card['app'], 'Bloat');
        expect(card['desktop_entry'], 'dev.slopbot.bloat');
        expect(card['actions'], contains('default'));
        expect(card['transient'], isTrue);
        expect(card['replaces'], 0);
        report['private_background_delivery'] = true;
        // The fixture's room rule requests a sound and Bloat's sound is on.
        expect(notices.last.noisy, isTrue, reason: 'fixture Matrix sound rule');
        expect(card['sound_name'], 'message-new-instant');
        expect(card['suppress_sound'], isFalse);
        report['named_sound'] = true;

        final beforeBurst = calls().length;
        await send(count: 3);
        await until(() {
          final events = calls();
          final showing = visible(events);
          return showing.length == 1 &&
              events
                  .skip(beforeBurst)
                  .any((call) => identical(call, showing.single));
        }, 'a new notification from the burst is the only visible card');
        report['coalesced_one_card'] = true;

        // A click while minimized brings the same window forward in the other
        // conversation, and reading it withdraws the card.
        await send(other: true);
        await until(() => visible().length == 2, 'a card for the other room');
        expect(notices.last.noisy, isFalse, reason: 'quiet fixture room');
        card = visible().last;
        expect(card['sound_name'], isNull);
        expect(card['suppress_sound'], isTrue);
        report['quiet_room_silent'] = true;
        await gdbus([
          '--dest',
          'org.freedesktop.Notifications',
          '--object-path',
          '/org/freedesktop/Notifications',
          '--method',
          'dev.slopbot.NotificationFixture.Invoke',
          '${card['notify']}',
          'default',
        ]);
        await until(
          () async =>
              (await desktop.status()).focused &&
              chat.selection.value?.id == other,
          'click revealed the window in the notified conversation',
        );
        await until(
          () => visible().every((c) => c['notify'] != card['notify']),
          'reading withdrew the clicked card',
        );
        report['click_reveals_and_routes'] = true;
        await chat.selectRoom(target);
        await until(() => visible().isEmpty, 'reading withdrew the other card');
        report['read_withdraws'] = true;

        await current().notifications!.preferences(
          const NotificationPreferences(
            enabled: true,
            previews: true,
            sound: false,
          ),
        );
        await focus(false);
        await send();
        await until(
          () => visible().any(
            (c) => (c['body'] as String).contains('Notification fixture'),
          ),
          'opted-in preview',
        );
        card = visible().last;
        expect(card['title'], isNot('Bloat'));
        expect(card['sound_name'], isNull);
        expect(card['suppress_sound'], isTrue);
        report['preview_opt_in_silent'] = true;
        await current().notifications!.preferences(
          const NotificationPreferences(enabled: true, previews: false),
        );
        await until(() => visible().isEmpty, 'previews withdrawn on opt-out');
        report['opt_out_withdraws_previews'] = true;

        // The server exits (as dunst or mako may); the next card starts it again.
        final first = card['pid'] as int;
        expect(Process.killPid(first), isTrue);
        await until(
          () async => (await gdbus([
            '--dest',
            'org.freedesktop.DBus',
            '--object-path',
            '/org/freedesktop/DBus',
            '--method',
            'org.freedesktop.DBus.NameHasOwner',
            'org.freedesktop.Notifications',
          ])).contains('false'),
          'notification server exited',
        );
        await send();
        await until(
          () => cards().any((c) => c['pid'] != first),
          'a new server delivered the next card',
        );
        expect(cards().last['title'], 'Bloat');
        report['server_restarted_on_demand'] = true;

        await until(() => visible().isNotEmpty, 'a card before sign-out');
        await current().onLogout();
        await until(
          () => find.byType(DesktopShell).evaluate().isEmpty,
          'real account sign-out',
        );
        await until(() => visible().isEmpty, 'sign-out withdrew every card');
        report['sign_out_withdraws'] = true;
        report['completed'] = true;
      } finally {
        // ignore: avoid_print
        print('BLOAT_LINUX_NOTIFICATIONS_RESULT ${jsonEncode(report)}');
        await tester.pumpWidget(const SizedBox.shrink());
        await controller?.dispose();
        await backend?.logout();
        await incoming?.cancel();
        if (backend != null) {
          await vault.deleteArchivedStoreKey(backend.notificationAccountId);
        }
        await vault.delete();
        if (await Directory(root).exists()) {
          await Directory(root).delete(recursive: true);
        }
      }
    },
    skip: !Platform.isLinux,
    timeout: timeout,
  );
}
