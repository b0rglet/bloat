import 'dart:async';

import 'package:bloat/app/bloat_app.dart';
import 'package:bloat/app/desktop_shell.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/chat_backend.dart';
import 'package:bloat/features/auth/login_screen.dart';
import 'package:bloat/platform/quit_presentation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'chat_controller_test.dart' show ControlledBackend;
import 'support/generic_platform.dart';

class _Backend extends ControlledBackend {
  int closes = 0;
  @override
  Future<void> shutdown() async {
    closes++;
    await super.shutdown();
  }
}

class _Presentation extends QuitPresentation {
  final gate = Completer<void>();
  void Function()? reopen;
  @override
  void attach(void Function() callback) => reopen = callback;
  @override
  void dispose() => reopen = null;
  @override
  Future<bool> isUserInitiated() async => true;
  @override
  Future<void> begin() => gate.future;
}

Future<Object?> _exit(WidgetTester tester) async {
  Object? response;
  await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
    'flutter/platform',
    const JSONMethodCodec().encodeMethodCall(
      const MethodCall('System.requestAppExit'),
    ),
    (data) => response = const JSONMethodCodec().decodeEnvelope(data!),
  );
  return response;
}

void main() {
  useGenericPlatform();
  genericTestWidgets(
    'password sign-in completing after unmount closes its account',
    (tester) async {
      final result = Completer<ChatBackend>();
      final backend = _Backend();
      var opened = false;
      var requested = false;
      await tester.pumpWidget(
        BloatApplication(
          home: LoginScreen(
            signIn:
                ({required homeserver, required username, required password}) {
                  requested = true;
                  return result.future;
                },
            onSignedIn: (_) => opened = true,
          ),
        ),
      );
      final fields = find.byType(EditableText);
      await tester.enterText(fields.at(1), 'alice');
      await tester.enterText(fields.at(2), 'disposable-test-password');
      await tester.ensureVisible(find.text('Sign in'));
      await tester.tap(find.text('Sign in'));
      await tester.pump();
      expect(requested, isTrue);
      await tester.pumpWidget(const SizedBox());
      result.complete(backend);
      await tester.pumpAndSettle();
      expect(opened, isFalse);
      expect(backend.closes, 1);
      expect(tester.takeException(), isNull);
    },
  );

  for (final arrival in ['restore', 'sign-in']) {
    genericTestWidgets(
      '$arrival arriving during cancelled quit retains one owner',
      (tester) async {
        final result = Completer<ChatBackend?>();
        final backend = _Backend();
        final presentation = _Presentation();
        var restores = 0;
        await tester.pumpWidget(
          BloatApp(
            restoreSession: () {
              restores++;
              return arrival == 'restore' ? result.future : Future.value();
            },
            quitPresentation: presentation,
          ),
        );
        await tester.pump();
        final signIn = arrival == 'sign-in'
            ? tester.widget<LoginScreen>(find.byType(LoginScreen)).onSignedIn
            : null;
        final exit = _exit(tester);
        await tester.pump();
        if (signIn != null) {
          signIn(backend);
        } else {
          result.complete(backend);
        }
        await tester.pump();
        expect(find.byType(DesktopShell), findsNothing);
        presentation.reopen!();
        presentation.gate.complete();
        await tester.pumpAndSettle();
        expect(await exit, {'response': 'cancel'});
        expect(
          tester
              .widget<DesktopShell>(find.byType(DesktopShell))
              .controller
              .backend,
          same(backend),
        );
        expect(backend.closes, 0);
        expect(restores, 1);
        await tester.pumpWidget(const SizedBox());
        await tester.pumpAndSettle();
        expect(backend.closes, 1);
      },
    );
  }

  genericTestWidgets(
    'a restore completing after approved quit is closed without attaching',
    (tester) async {
      final result = Completer<ChatBackend?>();
      final backend = _Backend();
      final presentation = _Presentation()..gate.complete();
      await tester.pumpWidget(
        BloatApp(
          restoreSession: () => result.future,
          quitPresentation: presentation,
        ),
      );
      await tester.pump();
      final exit = _exit(tester);
      await tester.pump();
      expect(await exit, {'response': 'exit'});
      result.complete(backend);
      await tester.pump();
      expect(find.byType(DesktopShell), findsNothing);
      expect(backend.closes, 1);
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
    },
  );

  genericTestWidgets(
    'a restore arriving during quit cannot attach a new chat owner',
    (tester) async {
      final result = Completer<ChatBackend?>();
      final backend = _Backend();
      final presentation = _Presentation();
      await tester.pumpWidget(
        BloatApp(
          restoreSession: () => result.future,
          quitPresentation: presentation,
        ),
      );
      await tester.pump();
      final exit = _exit(tester);
      await tester.pump();
      result.complete(backend);
      await tester.pump();
      expect(find.byType(DesktopShell), findsNothing);
      presentation.gate.complete();
      await tester.pump();
      expect(await exit, {'response': 'exit'});
      expect(backend.closes, 1);
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
    },
  );
}
