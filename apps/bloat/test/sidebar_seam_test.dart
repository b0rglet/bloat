import 'package:bloat/app/desktop_shell.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/appearance.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:flutter_test/flutter_test.dart';

import 'chat_controller_test.dart';
import 'navigation_chrome_test.dart' show GroupedBackend;
import 'thread_panes_test.dart' show settleController;

void main() {
  for (final palette in BloatPalette.values) {
    for (final width in [760.0, 1320.0]) {
      testWidgets(
        'sidebar and chat headers meet without a gutter ($palette, $width)',
        (tester) async {
          tester.view.physicalSize = Size(width, 780);
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.resetPhysicalSize);
          addTearDown(tester.view.resetDevicePixelRatio);
          final backend = GroupedBackend();
          final main = ChatController(backend)..start();
          await main.selectRoom(firstRoom);
          backend.publish(main, 'Main message');
          final preferences = AppearancePreferences(palette: palette);
          await tester.pumpWidget(
            BloatApplication(
              theme: BloatThemeData(
                glass: bloatGlassTheme(preferences),
                preferences: preferences,
              ),
              home: DesktopShell(
                controller: main,
                onLogout: () async {},
                onToggleTheme: () {},
              ),
            ),
          );
          await tester.pumpAndSettle();
          final sidebar = tester.getRect(
            find.byKey(const ValueKey('sidebar-glass')),
          );
          final toolbar = tester.getRect(
            find.byKey(const ValueKey('conversation-toolbar')),
          );
          expect(sidebar.right, toolbar.left);
          final header = find.byKey(const ValueKey('room-sidebar-header'));
          expect(tester.getRect(header).top, toolbar.top);
          expect(tester.getRect(header).height, toolbar.height);
          expect(
            tester.widget<Container>(header).color,
            tester
                .widget<Container>(
                  find.byKey(const ValueKey('conversation-toolbar')),
                )
                .color,
          );
          final handle = tester.getRect(
            find.byKey(const ValueKey('sidebar-resize')),
          );
          expect(handle.left, lessThan(sidebar.right));
          expect(handle.right, greaterThan(sidebar.right));
          expect(handle.height, sidebar.height);
          expect(tester.takeException(), isNull);
          await tester.pumpWidget(const SizedBox());
          await settleController(tester, main.dispose());
        },
        variant: TargetPlatformVariant({
          TargetPlatform.macOS,
          TargetPlatform.windows,
          TargetPlatform.linux,
        }),
      );
    }
  }
}
