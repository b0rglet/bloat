import 'package:bloat/app/bloat_app.dart';
import 'package:bloat/app/mobile_shell.dart';
import 'package:bloat/platform/app_preferences.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'chat_controller_test.dart' show firstRoom;
import 'workspace_controller_test.dart' show WorkspaceTestBackend;

class _Backend extends WorkspaceTestBackend {
  _Backend(this.userId);
  @override
  final String userId;
}

class _Preferences extends AppPreferencesStore {
  AppPreferences? saved;
  @override
  Future<void> write(AppPreferences value) async => saved = value;
}

void main() {
  testWidgets(
    'suspension flushes every pending draft and app settings before debounce',
    (tester) async {
      final messenger = tester.binding.defaultBinaryMessenger;
      const channel = EventChannel('fold_layout/layout');
      messenger.setMockStreamHandler(
        channel,
        MockStreamHandler.inline(onListen: (_, _) {}),
      );
      addTearDown(() => messenger.setMockStreamHandler(channel, null));
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final first = _Backend('@a:test'), second = _Backend('@b:test');
      final preferences = _Preferences();
      await tester.pumpWidget(
        BloatApp(
          initialBackends: [first, second],
          preferencesStore: preferences,
        ),
      );
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 1));
      final shell = tester.widget<MobileShell>(find.byType(MobileShell));
      final background = shell.navigation.account(second.userId)!.controller!;
      final lifecycle = tester.binding.handleAppLifecycleStateChanged;
      addTearDown(() => lifecycle(AppLifecycleState.resumed));
      for (final state in [
        AppLifecycleState.inactive,
        AppLifecycleState.hidden,
        AppLifecycleState.paused,
      ]) {
        shell.controller.saveComposerText(firstRoom.id, 'A ${state.name}');
        background.saveComposerText(firstRoom.id, 'B ${state.name}');
        final recent = !shell.navigation.recentRoomsFirst;
        shell.navigation.setRecentRoomsFirst(recent);
        expect(first.saved?.drafts[firstRoom.id], isNot('A ${state.name}'));
        expect(second.saved?.drafts[firstRoom.id], isNot('B ${state.name}'));
        expect(preferences.saved?.recentRoomsFirst, isNot(recent));
        lifecycle(state);
        await tester.pump();
        expect(first.saved?.drafts[firstRoom.id], 'A ${state.name}');
        expect(second.saved?.drafts[firstRoom.id], 'B ${state.name}');
        expect(preferences.saved?.recentRoomsFirst, recent);
      }
      lifecycle(AppLifecycleState.hidden);
      lifecycle(AppLifecycleState.inactive);
      lifecycle(AppLifecycleState.resumed);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    },
    variant: TargetPlatformVariant({
      TargetPlatform.iOS,
      TargetPlatform.android,
    }),
  );
}
