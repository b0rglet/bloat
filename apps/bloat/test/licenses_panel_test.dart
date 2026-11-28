import 'dart:async';
import 'dart:convert';

import 'package:bloat/app/bloat_app.dart';
import 'package:bloat/app/desktop_shell.dart';
import 'package:bloat/app/glass_widgets.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/chat_backend.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/features/about/licenses_panel.dart';
import 'package:bloat/features/auth/login_screen.dart';
import 'package:bloat/platform/about_menu.dart';
import 'package:bloat/platform/desktop_services.dart';
import 'package:bloat/platform/quit_presentation.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'notification_coordinator_test.dart' show TestDesktop;
import 'read_coordinator_test.dart' show ReadTestBackend;
import 'read_state_test.dart' show ids, message;
import 'support/generic_platform.dart';

class _LicenseBundle extends CachingAssetBundle {
  bool fail = false;
  Completer<ByteData>? pendingSource;
  final List<int> source = [80, 75, 3, 4, 7, 8];

  @override
  Future<ByteData> load(String key) async {
    if (fail) throw StateError('fixture asset failure');
    if (key == 'assets/licenses/mpl-sources.zip') {
      if (pendingSource != null) return pendingSource!.future;
      // Exercise ByteData views whose offset differs from their buffer's.
      final padded = Uint8List.fromList([99, ...source, 99]);
      return ByteData.view(padded.buffer, 1, source.length);
    }
    if (key != 'assets/licenses/notices.json') throw StateError(key);
    return ByteData.sublistView(
      Uint8List.fromList(
        utf8.encode(
          jsonEncode({
            'licenses': [
              {
                'packages': ['Bloat'],
                'text': 'Bloat MIT permission and copyright',
              },
              {
                'packages': ['matrix-sdk 0.19.1'],
                'text': 'Native SDK Apache terms',
              },
              {
                'packages': ['eyeball 0.8.8'],
                'text': 'Covered MPL terms',
              },
            ],
          }),
        ),
      ),
    );
  }
}

Stream<LicenseEntry> _framework() => Stream.value(
  const LicenseEntryWithLineBreaks(['Flutter fixture'], 'Framework BSD terms'),
);

Future<bool> _nativeAbout(WidgetTester tester) async {
  ByteData? reply;
  await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
    'dev.slopbot.bloat/about',
    const StandardMethodCodec().encodeMethodCall(const MethodCall('show')),
    (value) => reply = value,
  );
  await tester.pump();
  return const StandardMethodCodec().decodeEnvelope(reply!) as bool;
}

class _GatedQuit extends QuitPresentation {
  final request = Completer<bool>();
  @override
  Future<bool> isUserInitiated() => request.future;
}

Future<void> _open(
  WidgetTester tester,
  _LicenseBundle bundle, {
  Future<bool> Function(String, Uint8List)? save,
}) async {
  await tester.pumpWidget(
    BloatApplication(
      home: Builder(
        builder: (context) => Center(
          child: BloatButton(
            onPressed: () => showBloatDialog<void>(
              context: context,
              builder: (_) => LicensesPanel(
                bundle: bundle,
                frameworkLicenses: _framework,
                saveSource: save,
              ),
            ),
            child: const Text('Open'),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('Open'));
  await tester.pumpAndSettle();
}

void main() {
  useGenericPlatform();
  genericTestWidgets('Linux offers source export and keeps licenses readable', (
    tester,
  ) async {
    await _open(tester, _LicenseBundle());
    final save = find.ancestor(
      of: find.text('Save MPL source…'),
      matching: find.byType(BloatTextButton),
    );
    expect(tester.widget<BloatTextButton>(save).onPressed, isNotNull);
    expect(
      find.text('Saving the source archive is unavailable on this platform.'),
      findsNothing,
    );
    await tester.tap(find.text('matrix-sdk 0.19.1'));
    await tester.pumpAndSettle();
    expect(find.text('Native SDK Apache terms'), findsOneWidget);
    expect(find.text('Source archive saved.'), findsNothing);
    expect(tester.takeException(), isNull);
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  genericTestWidgets('unsupported source export explains the missing service', (
    tester,
  ) async {
    await _open(
      tester,
      _LicenseBundle(),
      save: (_, _) async {
        throw PlatformException(
          code: 'unsupported',
          message: 'Private platform detail',
        );
      },
    );
    await tester.tap(find.text('Save MPL source…'));
    await tester.pumpAndSettle();
    expect(
      find.text('Saving the source archive is unavailable on this platform.'),
      findsOneWidget,
    );
    expect(find.textContaining('Private platform detail'), findsNothing);
    expect(find.text('Source archive saved.'), findsNothing);
  });

  for (final restoring in [true, false]) {
    genericTestWidgets(
      'About blocks reads after late ${restoring ? 'restore' : 'sign-in'} until dismissed',
      (tester) async {
        LicenseRegistry.reset();
        addTearDown(LicenseRegistry.reset);
        final restored = Completer<ChatBackend?>();
        final backend = ReadTestBackend();
        final desktop = TestDesktop()
          ..current = const DesktopStatus(permission: 'denied', focused: true);
        addTearDown(() async {
          await tester.pumpWidget(const SizedBox());
          await tester.pumpAndSettle();
          await backend.roomStream.close();
          await desktop.eventStream.close();
        });
        await tester.pumpWidget(
          DefaultAssetBundle(
            bundle: _LicenseBundle(),
            child: BloatApp(
              restoreSession: restoring
                  ? () => restored.future
                  : () async => null,
              desktopServices: desktop,
            ),
          ),
        );
        await tester.pump();
        expect(await _nativeAbout(tester), isTrue);
        await tester.pump(const Duration(milliseconds: 200));
        expect(find.byType(LicensesPanel), findsOneWidget);
        if (restoring) {
          restored.complete(backend);
        } else {
          tester
              .widget<LoginScreen>(find.byType(LoginScreen))
              .onSignedIn(backend);
        }
        await tester.pump();
        final controller = tester
            .widget<DesktopShell>(find.byType(DesktopShell))
            .controller;
        backend.roomStream.add(
          RoomListUpdate(
            rooms: [backend.current],
            status: ConnectionStatus.online,
          ),
        );
        await controller.selectRoom(backend.current);
        backend.timelines[controller.timelineGeneration]!.add(
          TimelineBatch(
            subscriptionId: controller.timelineGeneration,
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
        expect(controller.visibility.value.messages, isNotEmpty);
        expect(controller.conversationObscured.value, isTrue);
        expect(backend.calls, isEmpty);
        await tester.tap(find.text('Done'));
        await tester.pump(const Duration(seconds: 1));
        await tester.pump(const Duration(seconds: 1));
        expect(controller.conversationObscured.value, isFalse);
        expect(backend.calls, isNotEmpty);
        expect(tester.takeException(), isNull);
      },
    );
  }

  genericTestWidgets(
    'licenses combine native assets and framework notices with searchable details',
    (tester) async {
      await _open(tester, _LicenseBundle());
      expect(find.text('About Bloat'), findsOneWidget);
      expect(find.text('Bloat'), findsOneWidget);
      expect(find.text('Flutter fixture'), findsOneWidget);
      await tester.enterText(
        find.byKey(const ValueKey('license-search')),
        'MATRIX',
      );
      await tester.pump();
      expect(find.text('matrix-sdk 0.19.1'), findsOneWidget);
      expect(find.text('Bloat'), findsNothing);
      await tester.tap(find.text('matrix-sdk 0.19.1'));
      await tester.pumpAndSettle();
      expect(find.text('Native SDK Apache terms'), findsOneWidget);
      expect(find.byType(BloatSelectableText), findsOneWidget);
      await tester.tap(find.byIcon(CupertinoIcons.chevron_left));
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<BloatTextField>(
              find.byKey(const ValueKey('license-search')),
            )
            .controller!
            .text,
        'MATRIX',
      );
      await tester.enterText(
        find.byKey(const ValueKey('license-search')),
        'missing',
      );
      await tester.pump();
      expect(find.text('No matching components'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.byType(LicensesPanel), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  genericTestWidgets(
    'failed notice load can retry instead of silently omitting licenses',
    (tester) async {
      final bundle = _LicenseBundle()..fail = true;
      await _open(tester, bundle);
      expect(find.text('Could not load the license notices.'), findsOneWidget);
      bundle.fail = false;
      await tester.tap(find.text('Retry'));
      await tester.pumpAndSettle();
      expect(find.text('Bloat'), findsOneWidget);
      expect(find.text('Flutter fixture'), findsOneWidget);
      expect(find.text('Could not load the license notices.'), findsNothing);
    },
  );

  genericTestWidgets(
    'source save exports exact bundled bytes, cancellation stays quiet and failures can retry',
    (tester) async {
      final bundle = _LicenseBundle();
      var attempts = 0;
      await _open(
        tester,
        bundle,
        save: (name, bytes) async {
          expect(name, 'Bloat-MPL-source.zip');
          expect(bytes, bundle.source);
          attempts++;
          if (attempts == 1) return false;
          if (attempts == 2) throw StateError('fixture save failure');
          return true;
        },
      );
      await tester.tap(find.text('Save MPL source…'));
      await tester.pumpAndSettle();
      expect(find.text('Source archive saved.'), findsNothing);
      expect(find.textContaining('Could not save'), findsNothing);
      await tester.tap(find.text('Save MPL source…'));
      await tester.pumpAndSettle();
      expect(
        find.text('Could not save the source archive. Please try again.'),
        findsOneWidget,
      );
      await tester.tap(find.text('Save MPL source…'));
      await tester.pumpAndSettle();
      expect(find.text('Source archive saved.'), findsOneWidget);
      expect(find.textContaining('Could not save'), findsNothing);
      expect(attempts, 3);
    },
  );

  genericTestWidgets('About entry is available without signing in', (
    tester,
  ) async {
    var opened = 0;
    await tester.pumpWidget(
      BloatApplication(
        home: LoginScreen(
          signIn: ({
            required homeserver,
            required username,
            required password,
          }) async => throw StateError('Sign-in not needed'),
          onSignedIn: (_) {},
          onAbout: () => opened++,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(CupertinoIcons.info_circle));
    expect(opened, 1);
  });

  genericTestWidgets(
    'standalone source export targets its own view and ignores completion after close',
    (tester) async {
      const methods = MethodChannel('dev.slopbot.desktop_services/methods');
      final messenger = tester.binding.defaultBinaryMessenger;
      final saving = Completer<bool>();
      final calls = <MethodCall>[];
      final bundle = _LicenseBundle();
      var closed = 0;
      messenger.setMockMethodCallHandler(methods, (call) async {
        calls.add(call);
        expect(call.method, 'files.save');
        return saving.future;
      });
      addTearDown(() {
        messenger.setMockMethodCallHandler(methods, null);
        if (!saving.isCompleted) saving.complete(false);
      });
      await tester.pumpWidget(
        BloatApplication(
          home: LicensesPanel(
            standalone: true,
            viewId: 902,
            onDismiss: () => closed++,
            bundle: bundle,
            frameworkLicenses: _framework,
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Save MPL source…'));
      await tester.pump();
      expect(calls, hasLength(1));
      expect(calls.single.arguments, {
        'name': 'Bloat-MPL-source.zip',
        'bytes': bundle.source,
        'viewId': 902,
      });
      expect(find.text('Saving…'), findsOneWidget);
      await tester.tap(find.text('Done'));
      await tester.pump();
      expect(closed, 1);
      // The native window owner unmounts this tree and cancels its save sheet.
      // Model a late response already in flight when that disposal happened.
      await tester.pumpWidget(const SizedBox());
      saving.complete(true);
      await tester.pumpAndSettle();
      expect(find.text('Source archive saved.'), findsNothing);
      expect(calls, hasLength(1));
      expect(tester.takeException(), isNull);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );

  genericTestWidgets(
    'standalone Escape uses the owner callback without popping its home route',
    (tester) async {
      var closed = 0;
      await tester.pumpWidget(
        BloatApplication(
          home: LicensesPanel(
            standalone: true,
            onDismiss: () => closed++,
            bundle: _LicenseBundle(),
            frameworkLicenses: _framework,
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Bloat'));
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(closed, 1);
      expect(find.byType(LicensesPanel), findsOneWidget);
      expect(find.text('Bloat MIT permission and copyright'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  genericTestWidgets(
    'closing the pane during source loading does not open a late save dialog',
    (tester) async {
      final pending = Completer<ByteData>();
      final bundle = _LicenseBundle()..pendingSource = pending;
      var saves = 0;
      await _open(
        tester,
        bundle,
        save: (_, _) async {
          saves++;
          return true;
        },
      );
      await tester.tap(find.text('Save MPL source…'));
      await tester.pump();
      await tester.tap(find.text('Done'));
      await tester.pumpAndSettle();
      pending.complete(ByteData.sublistView(Uint8List.fromList(bundle.source)));
      await tester.pump();
      expect(saves, 0);
      expect(tester.takeException(), isNull);
    },
  );

  genericTestWidgets(
    'native About request only accepts an available pane owner',
    (tester) async {
      final menu = AboutMenu();
      var allowed = false;
      var calls = 0;
      menu.attach(() {
        calls++;
        return allowed;
      });
      addTearDown(menu.dispose);
      expect(await _nativeAbout(tester), isFalse);
      allowed = true;
      expect(await _nativeAbout(tester), isTrue);
      expect(calls, 2);
      final replacement = AboutMenu()..attach(() => false);
      addTearDown(replacement.dispose);
      menu.dispose();
      expect(await _nativeAbout(tester), isFalse);
    },
  );

  genericTestWidgets(
    'native About opens the real app pane once and declines during quit',
    (tester) async {
      LicenseRegistry.reset();
      LicenseRegistry.addLicense(_framework);
      addTearDown(LicenseRegistry.reset);
      final quit = _GatedQuit();
      await tester.pumpWidget(
        DefaultAssetBundle(
          bundle: _LicenseBundle(),
          child: BloatApp(
            restoreSession: () async => null,
            quitPresentation: quit,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(await _nativeAbout(tester), isTrue);
      await tester.pumpAndSettle();
      expect(find.byType(LicensesPanel), findsOneWidget);
      expect(find.text('Flutter fixture'), findsOneWidget);
      expect(await _nativeAbout(tester), isTrue);
      await tester.pumpAndSettle();
      expect(find.byType(LicensesPanel), findsOneWidget);
      await tester.tap(find.text('Done'));
      await tester.pumpAndSettle();
      final exit = tester.binding.defaultBinaryMessenger.handlePlatformMessage(
        'flutter/platform',
        const JSONMethodCodec().encodeMethodCall(
          const MethodCall('System.requestAppExit'),
        ),
        (_) {},
      );
      await tester.pump();
      expect(await _nativeAbout(tester), isFalse);
      expect(find.byType(LicensesPanel), findsNothing);
      quit.request.complete(false);
      await tester.pumpAndSettle();
      await exit;
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    },
  );
}
