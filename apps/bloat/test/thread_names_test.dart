import 'dart:async';

import 'package:bloat/app/glass_widgets.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/app/settings_panel.dart';
import 'package:bloat/core/account_navigation.dart';
import 'package:bloat/core/appearance.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/experimental_preferences.dart';
import 'package:bloat/core/thread_names.dart';
import 'package:bloat/features/threads/thread_name_widgets.dart';
import 'package:bloat/platform/app_preferences.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glass/glass.dart';

import 'chat_controller_test.dart' show ControlledBackend;

class _Backend extends ControlledBackend implements ThreadNamesBackend {
  final streams = <StreamController<ThreadName>>[];
  final names = <String>[];
  int cancelled = 0;
  final actions = <bool>[];
  @override
  Stream<ThreadName> watchThreadName(String roomId, String rootEventId) {
    final stream = StreamController<ThreadName>(onCancel: () => cancelled++);
    streams.add(stream);
    return stream.stream;
  }

  @override
  Future<void> setThreadName(
    String roomId,
    String rootEventId,
    String name,
  ) async {
    names.add(name);
  }

  @override
  Future<void> updateThreadNameSend(
    String roomId,
    String rootEventId, {
    required bool retry,
  }) async {
    actions.add(retry);
  }
}

ChatController _dialogController(WidgetTester tester, _Backend backend) {
  final chat = ChatController(backend);
  chat.threadNames.setEnabled(true);
  addTearDown(() async {
    await tester.pumpWidget(const SizedBox.shrink());
    await chat.dispose();
    for (final stream in backend.streams) {
      await stream.close();
    }
  });
  return chat;
}

void main() {
  test('experimental preferences default off, migrate and round trip', () {
    final legacy = const AppPreferences().toJson()..remove('experimental');
    expect(AppPreferences.fromJson(legacy).experimental.threadNames, isFalse);
    final enabled = AppPreferences.fromJson(
      legacy,
    ).copyWith(experimental: const ExperimentalPreferences(threadNames: true));
    expect(
      AppPreferences.fromJson(enabled.toJson()).experimental.threadNames,
      isTrue,
    );
    expect(
      enabled.copyWith(sidebarWidth: 300).experimental.threadNames,
      isTrue,
    );
  });

  test(
    'visible labels share subscriptions and disabling cancels them',
    () async {
      final backend = _Backend();
      final names = ThreadNamesController(backend);
      final releaseFirst = names.retain('!room:test', r'$root');
      final releaseSecond = names.retain('!room:test', r'$root');
      expect(backend.streams, isEmpty);
      names.setEnabled(true);
      expect(backend.streams, hasLength(1));
      backend.streams.single.add(
        const ThreadName(name: 'Planning', canRename: true),
      );
      await Future<void>.delayed(Duration.zero);
      expect(names.state('!room:test', r'$root').name, 'Planning');
      releaseFirst();
      expect(backend.cancelled, 0);
      names.setEnabled(false);
      expect(backend.cancelled, 1);
      expect(names.state('!room:test', r'$root').name, isNull);
      await expectLater(
        names.rename('!room:test', r'$root', 'Disabled'),
        throwsA(anything),
      );
      names.setEnabled(true);
      expect(backend.streams, hasLength(2));
      releaseSecond();
      expect(backend.cancelled, 2);
      names.dispose();
      for (final stream in backend.streams) {
        await stream.close();
      }
    },
  );

  testWidgets(
    'Experimental tab toggles names and honors preference availability',
    (tester) async {
      final appearance = ValueNotifier(const AppearancePreferences());
      final experiments = ValueNotifier(const ExperimentalPreferences());
      final unavailable = ValueNotifier<String?>(null);
      final navigation = AccountNavigation();
      await tester.pumpWidget(
        BloatApplication(
          home: SettingsPanel(
            appearance: appearance,
            appearanceUnavailable: unavailable,
            onAppearanceChanged: (value) => appearance.value = value,
            experimental: experiments,
            onExperimentalChanged: (value) => experiments.value = value,
            navigation: navigation,
            notificationsForAccount: (_) => null,
          ),
        ),
      );
      await tester.tap(find.text('Experimental'));
      await tester.pumpAndSettle();
      final toggle = find.byKey(const ValueKey('experimental-thread-names'));
      expect(tester.widget<GlassSwitch>(toggle).value, isFalse);
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(experiments.value.threadNames, isTrue);
      unavailable.value = 'Saved preferences are unavailable.';
      await tester.pumpAndSettle();
      expect(toggle, findsNothing);
      expect(find.text('Saved preferences are unavailable.'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
      appearance.dispose();
      experiments.dispose();
      unavailable.dispose();
      navigation.dispose();
    },
  );

  testWidgets(
    'rename dialog sends a name, supports clearing and disables with experiment',
    (tester) async {
      final backend = _Backend();
      final chat = _dialogController(tester, backend);
      await tester.pumpWidget(
        BloatApplication(
          home: ThreadNameBuilder(
            names: chat.threadNames,
            roomId: '!room:test',
            rootId: r'$root',
            builder: (context, name) => Center(
              child: BloatButton(
                onPressed: () =>
                    showThreadNameDialog(context, chat, '!room:test', r'$root'),
                child: Text(name.name ?? 'Original message'),
              ),
            ),
          ),
        ),
      );
      backend.streams.single.add(
        const ThreadName(name: 'Planning', canRename: true),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Planning'));
      await tester.pumpAndSettle();
      expect(backend.streams, hasLength(1));
      await tester.enterText(
        find.byKey(const ValueKey('thread-name-input')),
        '  Release planning  ',
      );
      await tester.tap(find.byKey(const ValueKey('save-thread-name')));
      await tester.pumpAndSettle();
      expect(backend.names, ['Release planning']);
      await tester.tap(find.text('Planning'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('thread-name-input')),
        '',
      );
      await tester.tap(find.byKey(const ValueKey('save-thread-name')));
      await tester.pumpAndSettle();
      expect(backend.names, ['Release planning', '']);
      await tester.tap(find.text('Planning'));
      await tester.pumpAndSettle();
      chat.threadNames.setEnabled(false);
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<BloatButton>(find.byKey(const ValueKey('save-thread-name')))
            .onPressed,
        isNull,
      );
      expect(find.text('Original message'), findsOneWidget);
    },
  );

  testWidgets(
    'reloaded name populates an untouched dialog and preserves edits',
    (tester) async {
      final backend = _Backend();
      final chat = _dialogController(tester, backend);
      await tester.pumpWidget(
        BloatApplication(
          home: Builder(
            builder: (context) => BloatButton(
              onPressed: () =>
                  showThreadNameDialog(context, chat, '!room:test', r'$root'),
              child: const Text('Open'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
      backend.streams.single.add(const ThreadName(error: 'Unavailable'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Reload name'));
      await tester.pumpAndSettle();
      backend.streams.last.add(
        const ThreadName(name: 'Restored', canRename: true),
      );
      await tester.pumpAndSettle();
      final input = find.byKey(const ValueKey('thread-name-input'));
      expect(tester.widget<BloatTextField>(input).controller!.text, 'Restored');
      await tester.enterText(input, 'My edit');
      backend.streams.last.add(
        const ThreadName(name: 'Updated', canRename: true),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('save-thread-name')));
      await tester.pumpAndSettle();
      expect(backend.names, ['My edit']);
    },
  );

  testWidgets(
    'pending name exposes retry and cancellation without allowing another rename',
    (tester) async {
      final backend = _Backend();
      final chat = _dialogController(tester, backend);
      await tester.pumpWidget(
        BloatApplication(
          home: Builder(
            builder: (context) => Center(
              child: BloatButton(
                onPressed: () =>
                    showThreadNameDialog(context, chat, '!room:test', r'$root'),
                child: const Text('Open'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
      backend.streams.single.add(
        const ThreadName(
          canRename: true,
          pendingName: 'Queued',
          sendFailed: true,
        ),
      );
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<BloatButton>(find.byKey(const ValueKey('save-thread-name')))
            .onPressed,
        isNull,
      );
      await tester.tap(find.text('Retry sending'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Cancel queued name'));
      await tester.pumpAndSettle();
      expect(backend.actions, [true, false]);
    },
  );
}
