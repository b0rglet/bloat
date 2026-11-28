import 'package:bloat/app/bloat_app.dart';
import 'package:bloat/app/desktop_shell.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/account_backend.dart';
import 'package:flutter_test/flutter_test.dart';

import 'chat_controller_test.dart' show firstRoom;
import 'notification_router_test.dart'
    show AccountNotificationsBackend, RouterDesktop;
import 'support/generic_platform.dart';

void main() {
  useGenericPlatform();
  genericTestWidgets(
    'app retries a notification failure before coordinator attachment',
    (tester) async {
      tester.view.physicalSize = const Size(1180, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final desktop = RouterDesktop()..failStatus = true;
      final backend = AccountNotificationsBackend('startup-retry');
      await tester.pumpWidget(
        BloatApp(initialBackend: backend, desktopServices: desktop),
      );
      await tester.pump();
      expect(
        tester.widget<DesktopShell>(find.byType(DesktopShell)).notifications,
        isNull,
      );
      desktop.failStatus = false;
      await tester.pump(const Duration(seconds: 5));
      await tester.pump();
      expect(
        tester.widget<DesktopShell>(find.byType(DesktopShell)).notifications,
        isNotNull,
      );
      backend.incoming.add(
        IncomingMessageNotification(
          roomId: firstRoom.id,
          eventId: r'$recovered-startup',
          roomName: firstRoom.name,
          senderId: '@peer:test',
          senderName: 'Peer',
          body: 'A new message after the service recovers',
          timestamp: DateTime.now(),
        ),
      );
      await tester.pump(const Duration(milliseconds: 400));
      expect(desktop.delivered.map((value) => value['event']), [
        r'$recovered-startup',
      ]);
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      await backend.incoming.close();
      await desktop.eventStream.close();
    },
  );
}
