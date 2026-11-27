import 'package:bloat/dev/fixture_credentials.dart';
import 'package:bloat/dev/fixture_store.dart';

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bloat/app/bloat_app.dart';
import 'package:bloat/app/desktop_shell.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/account_backend.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/native_backend.dart';
import 'package:bloat/platform/desktop_services.dart';
import 'package:bloat/platform/session_vault.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';
import 'package:desktop_services/testing.dart' as os_test;

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;
  testWidgets('real macOS notification delivery and focus acceptance', (
    tester,
  ) async {
    final config = await fixtureEnvironment(profileFixture: true);
    expect(config['BLOAT_NOTIFICATION_ACCEPTANCE'], '1');
    final server = config['BLOAT_TEST_SERVER']!;
    expect(validFixtureServer(server), isTrue);
    const desktop = DesktopServices();
    final original = await desktop.status();
    final run = config['BLOAT_TEST_RUN']!;
    final root = await FixtureStore.notifications.prepare(
      await getApplicationSupportDirectory(),
      run,
      launchScope: config['BLOAT_TEST_LAUNCH_SCOPE'],
    );
    final vault = SessionVault(namespace: 'bloat.notifications.$run');
    NativeBackend? backend;
    ChatController? controller;
    StreamSubscription<IncomingMessageNotification>? incoming;
    final notices = <IncomingMessageNotification>[];
    final report = <String, Object>{
      'completed': false,
      'platform': 'macOS',
      'original_permission': original.permission,
    };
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
        // The report is bounded to a small object by the fixture proxy.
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

    Future<Map> snapshot() async =>
        await desktop.invoke<Map>('notificationTestState', {
          'account': backend!.notificationAccountId,
        }) ??
        {};
    Future<List<Map>> delivered() async =>
        ((await snapshot())['delivered'] as List).cast<Map>();
    Future<void> focus(bool bloat) async {
      await control({'kind': 'focus', 'helper': !bloat, 'pid': pid});
      await until(
        () async => (await desktop.status()).focused == bloat,
        'actual native application focus=$bloat',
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
      final shell = tester.widget<DesktopShell>(find.byType(DesktopShell));
      controller = shell.controller;
      await until(
        () =>
            controller!.rooms.value.length >= 2 &&
            controller.connection.value == ConnectionStatus.online,
        'joined encrypted rooms',
      );
      await backend.recoverKeys(config['BLOAT_TEST_ALICE_RECOVERY']!);
      await controller.selectRoom(
        controller.rooms.value.firstWhere(
          (room) => room.id == config['BLOAT_TEST_ROOM'],
        ),
      );
      await until(
        () => !controller!.timeline.value.loading,
        'active encrypted conversation',
      );
      await focus(false);
      await focus(true);
      report['native_focus_transitions'] = true;
      var status = await desktop.status();
      if (!status.authorized) {
        final access = await control({'kind': 'capabilities'});
        if (access['postEvents'] != true) {
          report['blocked'] =
              'macOS_notification_authorization_and_accessibility';
          debugPrint(
            'Notification acceptance: native focus passed; delivery blocked by OS authorization and unavailable mouse access.',
          );
          fail('OS authorization blocked notification delivery.');
        }
        debugPrint(
          'Notification acceptance: OS authorization ${status.permission}; waiting for the system prompt/settings.',
        );
        if (status.permission == 'notDetermined') {
          status = await desktop.requestNotifications().timeout(
            const Duration(seconds: 120),
          );
        } else {
          await desktop.invoke<void>('notificationSettings');
          await until(
            () async => (await desktop.status()).authorized,
            'macOS notification authorization',
            seconds: 120,
          );
          status = await desktop.status();
        }
      }
      expect(status.authorized, isTrue);
      report['permission'] = status.permission;
      report['os_sound_enabled'] = status.sound;
      if (config['BLOAT_NOTIFICATION_LOCK_SCREEN'] == '1') {
        await shell.notifications!.preferences(
          const NotificationPreferences(
            enabled: true,
            previews: false,
            sound: false,
            badge: true,
          ),
        );
        await focus(false);
        await desktop.invoke<void>('clearAll');
        await send(other: true);
        await until(
          () async => (await delivered()).isNotEmpty,
          'unlocked background baseline',
        );
        report['unlocked_banner_observed'] =
            (await control({'kind': 'notification_visible'}))['visible'] ==
            true;
        await desktop.invoke<void>('clearAll');
        await until(
          () async => (await delivered()).isEmpty,
          'baseline cleared before lock',
        );
        expect((await control({'kind': 'lock_screen'}))['locked'], isTrue);
        await send(other: true);
        await until(
          () async => (await delivered()).isNotEmpty,
          'OS delivery while locked',
        );
        expect(
          (await control({'kind': 'capabilities'}))['desktopAvailable'],
          isFalse,
        );
        final lockedItems = await delivered();
        expect(lockedItems.single['title'], 'Bloat');
        expect(lockedItems.single['body'], 'New message');
        expect(lockedItems.single['event'], notices.last.eventId);
        report['delivered_while_locked'] = true;
        report['private_native_content'] = true;
        report['lock_screen_observation'] = await control({
          'kind': 'inspect_lock_screen',
        });
        // Only the user can supply authenticated unlock. Never synthesize it.
        await until(
          () async =>
              (await control({'kind': 'capabilities'}))['desktopAvailable'] ==
              true,
          'authenticated user unlock',
          seconds: 600,
        );
        report['authenticated_unlock_observed'] = true;
        await focus(true);
        await controller.selectRoom(
          controller.rooms.value.firstWhere(
            (r) => r.id == config['BLOAT_TEST_OTHER_ROOM'],
          ),
        );
        await until(
          () async =>
              (await delivered()).isEmpty && (await snapshot())['badge'] == '',
          'reading after unlock clears alert and badge',
        );
        report['read_cleanup_after_unlock'] = true;
        // Native retention/content are separate from visible lock-screen paint;
        // the host records OS evidence without asserting they are equivalent.
        report['completed'] = true;
        return;
      }
      await shell.notifications!.preferences(
        const NotificationPreferences(
          enabled: true,
          previews: false,
          sound: true,
          badge: true,
        ),
      );
      await focus(true);
      await send();
      expect(await delivered(), isEmpty);
      report['focused_conversation_suppressed'] = true;
      await focus(false);
      await send();
      await until(
        () async => (await delivered()).isNotEmpty,
        'OS-delivered background notification',
      );
      var items = await delivered();
      expect(items.single['title'], 'Bloat');
      expect(items.single['body'], 'New message');
      report['background_delivered'] = true;
      report['private_content'] = true;
      report['sound_requested'] = items.single['sound'] == true;
      expect(notices.last.noisy, isTrue, reason: 'fixture Matrix sound rule');
      expect(
        items.single['sound'],
        status.sound,
        reason: 'sound follows both the Matrix policy and OS setting',
      );
      await control({'kind': 'capture', 'name': 'background-private'});
      await send(count: 3);
      await until(
        () async => (await delivered()).single['event'] == notices.last.eventId,
        'coalesced latest event in Notification Center',
      );
      expect((await delivered()).length, 1);
      report['coalesced_one_per_room'] = true;
      await control({'kind': 'capture', 'name': 'coalesced'});
      // Reading without pressing a notification proves app-driven removal;
      // the OS may remove a clicked card by itself.
      await until(
        () async => (await snapshot())['badge'] != '',
        'unread messages produce a native Dock badge',
      );
      await focus(true);
      await until(
        () async =>
            (await delivered()).isEmpty && (await snapshot())['badge'] == '',
        'foreground reading clears the retained alert and Dock badge',
      );
      report['foreground_read_clears_alert_and_badge'] = true;
      await focus(false);
      await desktop.invoke<void>('clearAll');
      await until(
        () async => (await delivered()).isEmpty,
        'old fixture cards cleared',
      );
      final capabilities = await control({'kind': 'capabilities'});
      if (capabilities['accessibility'] == true) {
        expect(
          (await control({'kind': 'dnd', 'enabled': true}))['enabled'],
          isTrue,
        );
        await focus(false);
        await send(other: true);
        await until(
          () async => (await delivered()).isNotEmpty,
          'Focus retains the ordinary notification',
        );
        await Future<void>.delayed(const Duration(seconds: 2));
        expect(
          (await control({'kind': 'notification_visible'}))['visible'],
          isFalse,
        );
        await control({'kind': 'capture', 'name': 'focus-on'});
        report['focus_suppresses_banner'] = true;
        expect(
          (await control({'kind': 'dnd', 'enabled': false}))['enabled'],
          isFalse,
        );
        await Future<void>.delayed(const Duration(seconds: 2));
        await focus(false);
        await desktop.invoke<void>('clearAll');
        await until(
          () async => (await delivered()).isEmpty,
          'Focus fixture cleared',
        );
      }
      await send(other: true);
      await until(
        () async => (await delivered()).any(
          (n) => n['room'] == config['BLOAT_TEST_OTHER_ROOM'],
        ),
        'notification for another room',
      );
      expect(notices.last.noisy, isFalse, reason: 'quiet fixture Matrix room');
      expect(
        (await delivered())
            .where((n) => n['room'] == config['BLOAT_TEST_OTHER_ROOM'])
            .every((n) => n['sound'] == false),
        isTrue,
      );
      report['matrix_quiet_room_stays_silent'] = true;
      await control({'kind': 'capture', 'name': 'click-target'});
      if (capabilities['postEvents'] == true) {
        await until(
          () async =>
              (await control({'kind': 'notification_visible'}))['visible'] ==
              true,
          'fresh banner visible after Focus is disabled',
        );
        final nativeBeforeClick = await snapshot();
        final beforeResponse = nativeBeforeClick['responseCount'] as int;
        report['owns_notification_delegate'] =
            nativeBeforeClick['ownsDelegate'] == true;
        debugPrint(
          'Native notification delegate owned: ${nativeBeforeClick['ownsDelegate']}; responses: $beforeResponse',
        );
        debugPrint(
          'Notification acceptance: pressing the actual OS notification card.',
        );
        final action = await control({'kind': 'activate_notification'});
        expect(action['pressed'], isTrue);
        await until(
          () async =>
              controller!.selection.value?.id ==
                  config['BLOAT_TEST_OTHER_ROOM'] &&
              ((await snapshot())['responseCount'] as int) > beforeResponse,
          'real notification click routed to the other conversation',
          seconds: 30,
        );
        report['actual_click_routes_room'] = true;
        await until(
          () async => (await delivered()).every(
            (n) => n['room'] != config['BLOAT_TEST_OTHER_ROOM'],
          ),
          'read notification cleared',
        );
        report['read_clears_delivered'] = true;
      } else {
        report['actual_click'] = 'blocked_by_macos_accessibility';
      }
      await shell.notifications!.preferences(
        const NotificationPreferences(
          enabled: true,
          previews: true,
          sound: false,
        ),
      );
      await focus(false);
      await send(other: true);
      await until(
        () async => (await delivered()).any(
          (n) => (n['body'] as String).contains('Notification fixture'),
        ),
        'explicit notification preview',
      );
      items = await delivered();
      expect(
        items
            .where(
              (n) => (n['body'] as String).contains('Notification fixture'),
            )
            .every((n) => n['sound'] == false),
        isTrue,
      );
      report['preview_opt_in_and_silent_request'] = true;
      await control({'kind': 'capture', 'name': 'preview'});
      await shell.notifications!.preferences(
        const NotificationPreferences(enabled: true, previews: false),
      );
      await until(
        () async => (await delivered()).isEmpty,
        'retained previews cleared when disabled',
      );
      report['disabling_previews_clears_old_content'] = true;
      await desktop.invoke<void>('notificationTestCloseWindow');
      await until(
        () async => (await snapshot())['visible'] == false,
        'closed main window',
      );
      await send();
      await until(
        () async => (await delivered()).isNotEmpty,
        'closed-window notification delivery',
      );
      report['closed_window_keeps_sync_and_delivery'] = true;
      await control({'kind': 'capture', 'name': 'closed-window'});
      if (capabilities['accessibility'] == true) {
        final beforeResponse = (await snapshot())['responseCount'] as int;
        expect(
          (await control({'kind': 'activate_notification'}))['pressed'],
          isTrue,
        );
        await until(
          () async =>
              (await snapshot())['responseCount'] as int > beforeResponse &&
              controller!.selection.value?.id == config['BLOAT_TEST_ROOM'],
          'closed-window OS click received and routed',
        );
        report['closed_window_click'] = true;
      } else {
        await desktop.invoke<void>('showWindow');
      }
      await until(
        () async => (await snapshot())['visible'] == true,
        'reopened main window',
      );
      report['reopens_window'] = true;
      if (capabilities['accessibility'] == true) {
        await desktop.invoke<void>('clearAll');
        expect(
          (await control({
            'kind': 'authorization',
            'enabled': false,
          }))['enabled'],
          isFalse,
        );
        await focus(false);
        await focus(true);
        await until(
          () => shell.notifications!.status.value.permission == 'denied',
          'revoked OS permission refreshes in Bloat',
        );
        await focus(false);
        await send(other: true);
        expect(await delivered(), isEmpty);
        expect((await snapshot())['badge'], '');
        report['revocation_blocks_delivery'] = true;
        expect(
          (await control({
            'kind': 'authorization',
            'enabled': true,
          }))['enabled'],
          isTrue,
        );
        await focus(true);
        await until(
          () => shell.notifications!.status.value.authorized,
          'restored OS permission refreshes in Bloat',
        );
        await focus(false);
        await send(other: true);
        await until(
          () async => (await delivered()).isNotEmpty,
          'fresh delivery after restoring OS permission',
        );
        report['reauthorization_delivers'] = true;
      } else {
        await focus(false);
        await send(other: true);
        await until(
          () async => (await delivered()).isNotEmpty,
          'retained notification before logout',
        );
      }
      if (capabilities['accessibility'] == true) {
        await const os_test.DesktopTestProbe().holdNextResponse();
        final before = (await snapshot())['responseCount'] as int;
        expect(
          (await control({'kind': 'activate_notification'}))['pressed'],
          isTrue,
        );
        await until(
          () async =>
              (await snapshot())['heldResponse'] == true &&
              (await snapshot())['responseCount'] as int > before,
          'actual OS response held before account validation',
        );
      }
      await shell.onLogout();
      await until(
        () => find.byType(DesktopShell).evaluate().isEmpty,
        'real account logout',
      );
      await until(
        () async =>
            (await delivered()).isEmpty && (await snapshot())['badge'] == '',
        'logout clears native content and badge',
      );
      expect(await desktop.invoke<List>('takeOpens'), isEmpty);
      if (capabilities['accessibility'] == true) {
        expect(
          await const os_test.DesktopTestProbe().releaseResponse(),
          isFalse,
        );
        expect(await desktop.invoke<List>('takeOpens'), isEmpty);
        expect(find.byType(DesktopShell), findsNothing);
        report['stale_actual_os_response_rejected_after_logout'] = true;
      }
      report['logout_clears_native_state'] = true;
      report['completed'] = true;
    } finally {
      await desktop.invoke<void>('clearAll');
      await desktop.savePreferences(original.preferences);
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
      await control({'kind': 'report', 'report': report});
    }
  }, timeout: const Timeout(Duration(minutes: 12)));
}
