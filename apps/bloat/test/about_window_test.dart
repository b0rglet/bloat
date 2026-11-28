import 'dart:async';
import 'dart:convert';
import 'dart:ui' as ui;

import 'package:bloat/app/bloat_app.dart';
import 'package:bloat/app/desktop_shell.dart';
import 'package:bloat/app/glass_widgets.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/app/settings_panel.dart';
import 'package:bloat/core/chat_backend.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/preview_backend.dart';
import 'package:bloat/features/about/licenses_panel.dart';
import 'package:bloat/features/auth/login_screen.dart';
import 'package:bloat/platform/desktop_services.dart';
import 'package:bloat/platform/quit_presentation.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_app_windows.dart';
import 'notification_coordinator_test.dart' show TestDesktop;
import 'read_coordinator_test.dart' show ReadTestBackend;
import 'read_state_test.dart' show ids, message;
import 'support/generic_platform.dart';

class _Licenses extends CachingAssetBundle {
  @override
  Future<ByteData> load(String key) async {
    if (key != 'assets/licenses/notices.json') throw StateError(key);
    return ByteData.sublistView(
      Uint8List.fromList(
        utf8.encode(
          jsonEncode({
            'licenses': [
              {
                'packages': ['Bloat'],
                'text': 'Fixture MIT permission and copyright',
              },
            ],
          }),
        ),
      ),
    );
  }
}

class _Backend extends PreviewBackend {
  int starts = 0, shutdowns = 0;
  @override
  Stream<RoomListUpdate> watchRooms() {
    starts++;
    return super.watchRooms();
  }

  @override
  Future<void> shutdown() async {
    shutdowns++;
    await super.shutdown();
  }
}

class _Quit extends QuitPresentation {
  final decision = Completer<bool>();
  @override
  Future<bool> isUserInitiated() => decision.future;
}

Future<bool> _menu(WidgetTester tester, String name) async {
  ByteData? response;
  await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
    'dev.slopbot.bloat/$name',
    const StandardMethodCodec().encodeMethodCall(const MethodCall('show')),
    (value) => response = value,
  );
  await tester.pumpAndSettle();
  return const StandardMethodCodec().decodeEnvelope(response!) as bool;
}

DesktopShell _shell(WidgetTester tester) =>
    tester.widget<DesktopShell>(find.byType(DesktopShell));

Finder _insideAbout(Finder matching) =>
    find.descendant(of: find.byType(LicensesPanel), matching: matching);

Finder get _aboutButton => find.byWidgetPredicate(
  (widget) => widget is BloatIconButton && widget.tooltip == 'About Bloat',
);

Future<FakeAppWindows> _show(
  WidgetTester tester, {
  ChatBackend? backend,
  Future<ChatBackend?> Function()? restore,
  QuitPresentation quit = const QuitPresentation(),
  DesktopServices desktop = const DesktopServices(),
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(1180, 780);
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final windows = FakeAppWindows(tester.view);
  LicenseRegistry.reset();
  LicenseRegistry.addLicense(
    () => Stream.value(
      const LicenseEntryWithLineBreaks([
        'Framework fixture',
      ], 'Fixture framework license'),
    ),
  );
  addTearDown(() async {
    await tester.pumpWidget(
      const ViewCollection(views: []),
      wrapWithView: false,
    );
    await tester.pumpAndSettle();
    LicenseRegistry.reset();
  });
  await tester.pumpWidget(
    DefaultAssetBundle(
      bundle: _Licenses(),
      child: BloatApp(
        initialBackend: backend,
        restoreSession: restore ?? () async => null,
        windows: windows,
        quitPresentation: quit,
        desktopServices: desktop,
      ),
    ),
    wrapWithView: false,
  );
  // Restoration may deliberately remain pending, so avoid settling its busy
  // indicator until the test has completed that fixture future.
  await tester.pump();
  if (restore == null) await tester.pumpAndSettle();
  return windows;
}

void main() {
  useGenericPlatform();
  genericTestWidgets(
    'native About has its own view and reuses selected license on menu fronting',
    (tester) async {
      final backend = _Backend();
      final windows = await _show(tester, backend: backend);
      final owner = _shell(tester).controller;
      await owner.selectRoom(
        owner.rooms.value.firstWhere((room) => room.name == 'General'),
      );
      await tester.pumpAndSettle();
      final input = find.byKey(const ValueKey('message-input'));
      await tester.enterText(input, 'Preserve the main-window draft');
      await windows.hideMain();

      expect(await _menu(tester, 'about'), isTrue);
      final panel = tester.state(find.byType(LicensesPanel));
      final context = tester.element(find.byType(LicensesPanel));
      expect(
        tester.widget<LicensesPanel>(find.byType(LicensesPanel)).standalone,
        isTrue,
      );
      expect(View.of(context).viewId, windows.aboutViewId);
      expect(
        tester.widget<LicensesPanel>(find.byType(LicensesPanel)).viewId,
        windows.aboutViewId,
      );
      expect(
        Navigator.of(context),
        isNot(same(Navigator.of(tester.element(find.byType(DesktopShell))))),
      );
      expect(find.byType(BloatDialog), findsNothing);
      expect(find.text('Framework fixture'), findsOneWidget);
      expect(owner.conversationObscured.value, isFalse);
      await tester.tap(_insideAbout(find.text('Bloat')));
      await tester.pumpAndSettle();
      expect(find.text('Fixture MIT permission and copyright'), findsOneWidget);

      expect(await _menu(tester, 'about'), isTrue);
      expect(windows.aboutShowCalls, 2);
      expect(windows.aboutCreations, 1);
      expect(tester.state(find.byType(LicensesPanel)), same(panel));
      expect(find.text('Fixture MIT permission and copyright'), findsOneWidget);
      expect(windows.mainVisible, isFalse);
      expect(windows.mainShows, 0);
      expect(_shell(tester).controller, same(owner));
      expect(backend.starts, 1);
      expect(backend.shutdowns, 0);
      expect(
        tester.widget<BloatTextField>(input).controller!.text,
        'Preserve the main-window draft',
      );
      expect(tester.takeException(), isNull);
    },
  );

  for (final close in ['Done', 'Escape', 'native']) {
    genericTestWidgets(
      'About $close closes only its window while Settings remains',
      (tester) async {
        final backend = _Backend();
        final windows = await _show(tester, backend: backend);
        expect(await _menu(tester, 'settings'), isTrue);
        final settings = tester.state(find.byType(SettingsPanel));
        expect(await _menu(tester, 'about'), isTrue);
        expect(find.byType(BloatApplication), findsNWidgets(3));
        if (close == 'Done') {
          await tester.tap(_insideAbout(find.text('Done')));
        } else if (close == 'Escape') {
          // Focus this view before sending the process-wide keyboard event.
          await tester.tap(_insideAbout(find.text('Bloat')));
          await tester.pump();
          await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        } else {
          await windows.onCloseAbout!();
        }
        await tester.pumpAndSettle();
        expect(windows.aboutCloseCalls, 1);
        expect(windows.aboutOpen, isFalse);
        expect(find.byType(LicensesPanel), findsNothing);
        expect(windows.settingsOpen, isTrue);
        expect(tester.state(find.byType(SettingsPanel)), same(settings));
        expect(windows.closeCalls, 0);
        expect(backend.starts, 1);
        expect(backend.shutdowns, 0);
        expect(await _menu(tester, 'about'), isTrue);
        expect(windows.aboutCreations, 2);
        expect(find.text('About Bloat'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );
  }

  genericTestWidgets(
    'failed About close keeps its license selection and permits retry',
    (tester) async {
      final windows = await _show(tester);
      expect(await _menu(tester, 'about'), isTrue);
      await tester.tap(_insideAbout(find.text('Bloat')));
      await tester.pumpAndSettle();
      final panel = tester.state(find.byType(LicensesPanel));
      final viewId = windows.aboutViewId;
      final gate = windows.aboutHideGate = Completer<void>();
      final closing = windows.onCloseAbout!();
      await tester.pump();
      expect(windows.aboutCloseCalls, 1);
      gate.completeError(PlatformException(code: 'fixture-close-failed'));
      await closing;
      await tester.pumpAndSettle();
      expect(windows.aboutOpen, isTrue);
      expect(windows.aboutViewId, viewId);
      expect(tester.state(find.byType(LicensesPanel)), same(panel));
      expect(find.text('Fixture MIT permission and copyright'), findsOneWidget);
      final aboutView = find.byWidgetPredicate(
        (widget) => widget is View && widget.view.viewId == viewId,
      );
      expect(
        find.descendant(
          of: aboutView,
          matching: find.text('Could not close the About window. Try again.'),
        ),
        findsOneWidget,
      );
      expect(windows.mainShows, 0);
      windows.aboutHideGate = null;
      await windows.onCloseAbout!();
      await tester.pumpAndSettle();
      expect(windows.aboutCloseCalls, 2);
      expect(windows.aboutOpen, isFalse);
      expect(find.byType(LicensesPanel), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  genericTestWidgets(
    'About remains available throughout saved-session restoration',
    (tester) async {
      final restored = Completer<ChatBackend?>();
      final windows = await _show(tester, restore: () => restored.future);
      addTearDown(() {
        if (!restored.isCompleted) restored.complete(null);
      });
      // A restoring main window animates, so send the menu request without
      // waiting for every view to become idle.
      ByteData? response;
      await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
        'dev.slopbot.bloat/about',
        const StandardMethodCodec().encodeMethodCall(const MethodCall('show')),
        (value) => response = value,
      );
      for (var i = 0; i < 5; i++) {
        await tester.pump(const Duration(milliseconds: 20));
      }
      expect(const StandardMethodCodec().decodeEnvelope(response!), isTrue);
      expect(find.byType(LicensesPanel), findsOneWidget);
      final panel = tester.state(find.byType(LicensesPanel));
      restored.complete(null);
      await tester.pumpAndSettle();
      expect(find.byType(LoginScreen), findsOneWidget);
      expect(tester.state(find.byType(LicensesPanel)), same(panel));
      expect(windows.aboutCreations, 1);
      await tester.tap(_insideAbout(find.text('Done')));
      await tester.pumpAndSettle();
      expect(find.byType(LoginScreen), findsOneWidget);
      expect(windows.mainShows, 0);
      expect(tester.takeException(), isNull);
    },
  );

  genericTestWidgets(
    'About menu declines while quit is pending and after exit is approved',
    (tester) async {
      final quit = _Quit();
      final windows = await _show(tester, quit: quit);
      await windows.hideMain();
      expect(await _menu(tester, 'about'), isTrue);
      final panel = tester.state(find.byType(LicensesPanel));
      final exiting = tester.binding.handleRequestAppExit();
      await tester.pump();
      expect(await _menu(tester, 'about'), isFalse);
      expect(windows.aboutShowCalls, 1);
      expect(tester.state(find.byType(LicensesPanel)), same(panel));
      quit.decision.complete(false);
      await tester.pumpAndSettle();
      expect(await exiting, ui.AppExitResponse.exit);
      expect(await _menu(tester, 'about'), isFalse);
      expect(windows.aboutShowCalls, 1);
      expect(windows.aboutCreations, 1);
      expect(windows.mainVisible, isFalse);
      expect(windows.mainShows, 0);
      expect(tester.takeException(), isNull);
    },
  );

  genericTestWidgets(
    'About does not mark hidden main messages read until main focus returns',
    (tester) async {
      final backend = ReadTestBackend();
      final desktop = TestDesktop()
        ..current = const DesktopStatus(permission: 'denied', focused: false);
      final windows = await _show(tester, backend: backend, desktop: desktop);
      addTearDown(() async {
        await backend.roomStream.close();
        await desktop.eventStream.close();
      });
      await windows.hideMain();
      expect(await _menu(tester, 'about'), isTrue);
      final owner = _shell(tester).controller;
      backend.roomStream.add(
        RoomListUpdate(
          rooms: [backend.current],
          status: ConnectionStatus.online,
        ),
      );
      await owner.selectRoom(backend.current);
      backend.timelines[owner.timelineGeneration]!.add(
        TimelineBatch(
          subscriptionId: owner.timelineGeneration,
          sequence: 0,
          messages: ids.map(message).toList(),
          readEventId: r'$z',
          fullyReadEventId: r'$z',
          readStartKnown: true,
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(seconds: 1));
      expect(owner.visibility.value.messages, isNotEmpty);
      expect(owner.conversationObscured.value, isFalse);
      expect(backend.calls, isEmpty);
      await tester.tap(_insideAbout(find.text('Done')));
      await tester.pumpAndSettle();
      expect(backend.calls, isEmpty);
      expect(windows.mainVisible, isFalse);
      expect(windows.mainShows, 0);
      await windows.showMain();
      desktop.current = const DesktopStatus(
        permission: 'denied',
        focused: true,
      );
      desktop.eventStream.add(const DesktopFocusChanged(true));
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(seconds: 1));
      expect(backend.calls, isNotEmpty);
      expect(tester.takeException(), isNull);
    },
  );

  genericTestWidgets(
    'minimum About window retains license navigation and direct Done',
    (tester) async {
      final windows = await _show(tester);
      expect(await _menu(tester, 'about'), isTrue);
      windows.about!.physicalSize = const Size(480, 420);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(_insideAbout(find.text('Done')).hitTestable(), findsOneWidget);
      await tester.tap(_insideAbout(find.text('Bloat')));
      await tester.pumpAndSettle();
      expect(find.text('Fixture MIT permission and copyright'), findsOneWidget);
      expect(_insideAbout(find.text('Done')).hitTestable(), findsOneWidget);
      await tester.tap(_insideAbout(find.text('Done')));
      await tester.pumpAndSettle();
      expect(windows.aboutOpen, isFalse);
      expect(find.byType(LoginScreen), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  genericTestWidgets(
    'failed About open can be retried without replacing the session',
    (tester) async {
      final backend = _Backend();
      final windows = await _show(tester, backend: backend);
      final owner = _shell(tester).controller;
      windows.failNextAbout = true;
      expect(await _menu(tester, 'about'), isTrue);
      expect(windows.aboutOpen, isFalse);
      expect(
        find.text('Could not open the About window. Try again.'),
        findsOneWidget,
      );
      expect(await _menu(tester, 'about'), isTrue);
      expect(windows.aboutShowCalls, 2);
      expect(windows.aboutCreations, 1);
      expect(_shell(tester).controller, same(owner));
      expect(backend.starts, 1);
      expect(backend.shutdowns, 0);
      expect(tester.takeException(), isNull);
    },
  );

  for (final signedIn in [false, true]) {
    genericTestWidgets(
      '${signedIn ? 'sidebar' : 'login'} About button follows platform convention',
      (tester) async {
        final windows = await _show(
          tester,
          backend: signedIn ? _Backend() : null,
        );
        if (defaultTargetPlatform == TargetPlatform.macOS) {
          expect(_aboutButton, findsNothing);
          expect(await _menu(tester, 'about'), isTrue);
        } else {
          expect(_aboutButton, findsOneWidget);
          await tester.tap(_aboutButton);
          await tester.pumpAndSettle();
        }
        expect(find.byType(LicensesPanel), findsOneWidget);
        expect(windows.aboutCreations, 1);
        expect(tester.takeException(), isNull);
      },
      variant: TargetPlatformVariant({
        TargetPlatform.macOS,
        TargetPlatform.linux,
        TargetPlatform.windows,
      }),
    );
  }
}
