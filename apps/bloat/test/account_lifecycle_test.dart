import 'dart:async';
import 'dart:io';

import 'package:bloat/app/bloat_app.dart';
import 'package:bloat/app/desktop_shell.dart';
import 'package:bloat/app/glass_widgets.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/account_lifecycle.dart';
import 'package:bloat/core/account_backend.dart';
import 'package:bloat/core/chat_backend.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/native_backend.dart';
import 'package:bloat/features/auth/login_screen.dart';
import 'package:bloat/platform/logout_intent.dart';
import 'package:bloat/platform/session_vault.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

import 'chat_controller_test.dart' show ControlledBackend;
import 'support/glass_finders.dart';
import 'session_persistence_test.dart' show account;
import 'support/generic_platform.dart';

class RevokedVault extends SessionVault {
  bool locked = true;
  bool archiveLocked = false;
  StoredAccount? saved = account('synthetic revoked token');
  StoredAccount? archived;
  int deletes = 0;
  @override
  Future<StoredAccount?> read() async => saved;
  @override
  Future<void> preserveStoreKey(StoredAccount account) async {
    if (archiveLocked) throw StateError('archive locked');
    archived = account;
  }

  @override
  Future<void> delete() async {
    deletes++;
    if (locked) throw StateError('locked');
    saved = null;
  }
}

class LoginResult implements NativeBackend {
  @override
  Future<void> shutdown() async {}
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class GatedBrowserAttempt extends BrowserLoginAttempt {
  final state = SignInCancellation();
  final authenticated = Completer<void>();
  final exchanged = Completer<void>();
  final stored = Completer<void>();
  final result = LoginResult();
  int cancelled = 0, writes = 0;
  bool? privateSession;
  @override
  ValueListenable<bool> get canCancel => state.canCancel;
  @override
  Future<NativeBackend> start({
    required String homeserver,
    String? clientId,
    bool privateBrowser = false,
  }) async {
    privateSession = privateBrowser;
    try {
      await authenticated.future;
      return await state.commit(() async {
        await exchanged.future;
        writes++;
        await stored.future;
        return result;
      });
    } finally {
      state.finish();
    }
  }

  @override
  Future<void> cancel() async {
    if (state.cancel()) cancelled++;
  }

  @override
  void dispose() {
    state.dispose();
    super.dispose();
  }
}

class LogoutBackend extends ControlledBackend {
  LogoutBackend({this.failBeforeRevocation = false});
  final bool failBeforeRevocation;
  bool revoked = false, failCleanup = true;
  int logoutCalls = 0;
  @override
  Future<void> logout() async {
    logoutCalls++;
    if (failBeforeRevocation) throw const ChatFailure('Network unavailable');
    revoked = true;
    if (failCleanup) throw const LogoutCleanupFailure();
  }
}

class IntentLogoutBackend extends LogoutBackend
    implements SignOutIntentBackend, SessionPersistenceBackend {
  final credentialWrite = Completer<void>();
  final calls = <String>[];
  bool signedOut = false;
  @override
  Future<void> markSignOutIntent() async {
    calls.add('intent');
    signedOut = true;
  }

  @override
  Future<void> flushSessionChecked() async {
    calls.add('credentials');
    await credentialWrite.future;
    throw const ChatFailure('Synthetic locked Keychain');
  }
}

void main() {
  useGenericPlatform();
  genericTestWidgets(
    'manual sign-out is recorded before a stalled or failed credential write',
    (tester) async {
      final backend = IntentLogoutBackend();
      await tester.pumpWidget(BloatApp(initialBackend: backend));
      await tester.pumpAndSettle();
      final shell = tester.widget<DesktopShell>(find.byType(DesktopShell));
      final signOut = expectLater(
        shell.onLogout(),
        throwsA(isA<PendingSignOutFailure>()),
      );
      await tester.pump();
      expect(backend.calls, ['intent', 'credentials']);
      expect(backend.signedOut, isTrue);
      expect(backend.logoutCalls, 0);
      backend.credentialWrite.complete();
      await signOut;
      expect(backend.signedOut, isTrue);
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
    },
  );
  test(
    'a failed OS cancellation can retry without permitting a commit',
    () async {
      final state = SignInCancellation();
      addTearDown(state.dispose);
      expect(state.cancel(), isTrue);
      state.allowCancellationRetry();
      expect(state.canCancel.value, isTrue);
      await expectLater(
        state.commit(() async => 'session'),
        throwsA(isA<ChatFailure>()),
      );
      expect(state.cancel(), isTrue);
    },
  );

  test(
    'cancellation before commit prevents all secure writes and opening',
    () async {
      final state = SignInCancellation();
      addTearDown(state.dispose);
      expect(state.cancel(), isTrue);
      var saved = false;
      await expectLater(
        state.commit(() async {
          saved = true;
        }),
        throwsA(isA<ChatFailure>()),
      );
      expect(saved, isFalse);
      expect(state.canCancel.value, isFalse);
    },
  );

  test('commit stops cancellation before awaiting secure storage', () async {
    final state = SignInCancellation();
    addTearDown(state.dispose);
    final stored = Completer<void>();
    var opened = false;
    final commit = state.commit(() async {
      await stored.future;
      opened = true;
      return 'session';
    });
    expect(state.canCancel.value, isFalse);
    expect(state.cancel(), isFalse);
    expect(opened, isFalse);
    stored.complete();
    expect(await commit, 'session');
    expect(opened, isTrue);
  });

  genericTestWidgets(
    'browser Cancel remains disabled while secure saving is pending',
    (tester) async {
      final attempt = GatedBrowserAttempt();
      final signedIn = <ChatBackend>[];
      await tester.pumpWidget(
        BloatApplication(
          home: LoginScreen(
            signIn: ({
              required homeserver,
              required username,
              required password,
            }) async => LoginResult(),
            browserAttempt: () => attempt,
            onSignedIn: signedIn.add,
          ),
        ),
      );
      await tester.ensureVisible(find.text('Continue in browser'));
      await tester.tap(find.text('Continue in browser'));
      await tester.pump();
      final cancel = find.widgetWithText(
        BloatTextButton,
        'Cancel browser sign-in',
      );
      expect(tester.widget<BloatTextButton>(cancel).onPressed, isNotNull);
      attempt.authenticated.complete();
      attempt.exchanged.complete();
      await tester.pump();
      expect(attempt.writes, 1);
      // Apple platforms use a private browser session unless it is turned off.
      expect(
        attempt.privateSession,
        defaultTargetPlatform == TargetPlatform.iOS ||
            defaultTargetPlatform == TargetPlatform.macOS,
      );
      expect(tester.widget<BloatTextButton>(cancel).onPressed, isNull);
      await attempt.cancel();
      expect(attempt.cancelled, 0);
      attempt.stored.complete();
      await tester.pumpAndSettle();
      expect(signedIn, [attempt.result]);
      await tester.pumpWidget(const SizedBox());
    },
    variant: TargetPlatformVariant({
      TargetPlatform.windows,
      TargetPlatform.iOS,
      TargetPlatform.android,
      TargetPlatform.macOS,
    }),
  );

  genericTestWidgets(
    'the private browser session can be turned off on Apple platforms',
    (tester) async {
      final attempt = GatedBrowserAttempt();
      await tester.pumpWidget(
        BloatApplication(
          home: LoginScreen(
            signIn: ({
              required homeserver,
              required username,
              required password,
            }) async => LoginResult(),
            browserAttempt: () => attempt,
            onSignedIn: (_) {},
          ),
        ),
      );
      final advanced = findGlassTooltip('Advanced browser settings');
      await tester.ensureVisible(advanced);
      await tester.tap(advanced);
      await tester.pumpAndSettle();
      final setting = find.byType(BloatSwitchTile);
      expect(tester.widget<BloatSwitchTile>(setting).value, isTrue);
      await tester.ensureVisible(setting);
      await tester.tap(setting);
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('Continue in browser'));
      await tester.tap(find.text('Continue in browser'));
      await tester.pump();
      expect(attempt.privateSession, isFalse);
      await attempt.cancel();
      await tester.pumpWidget(const SizedBox());
    },
    variant: TargetPlatformVariant({TargetPlatform.iOS, TargetPlatform.macOS}),
  );

  genericTestWidgets(
    'Android offers no private browser session it cannot guarantee',
    (tester) async {
      final attempt = GatedBrowserAttempt();
      await tester.pumpWidget(
        BloatApplication(
          home: LoginScreen(
            signIn: ({
              required homeserver,
              required username,
              required password,
            }) async => LoginResult(),
            browserAttempt: () => attempt,
            onSignedIn: (_) {},
          ),
        ),
      );
      final advanced = findGlassTooltip('Advanced browser settings');
      await tester.ensureVisible(advanced);
      await tester.tap(advanced);
      await tester.pumpAndSettle();
      expect(
        find.text('Registered OAuth client ID (optional)'),
        findsOneWidget,
      );
      expect(find.byType(BloatSwitchTile), findsNothing);
      await tester.ensureVisible(find.text('Continue in browser'));
      await tester.tap(find.text('Continue in browser'));
      await tester.pump();
      expect(attempt.privateSession, isFalse);
      await attempt.cancel();
      await tester.pumpWidget(const SizedBox());
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  genericTestWidgets(
    'browser Cancel is disabled during the token exchange too',
    (tester) async {
      final attempt = GatedBrowserAttempt();
      final signedIn = <ChatBackend>[];
      await tester.pumpWidget(
        BloatApplication(
          home: LoginScreen(
            signIn: ({
              required homeserver,
              required username,
              required password,
            }) async => LoginResult(),
            browserAttempt: () => attempt,
            onSignedIn: signedIn.add,
          ),
        ),
      );
      await tester.ensureVisible(find.text('Continue in browser'));
      await tester.tap(find.text('Continue in browser'));
      await tester.pump();
      attempt.authenticated.complete();
      await tester.pump();
      final cancel = find.widgetWithText(
        BloatTextButton,
        'Cancel browser sign-in',
      );
      expect(tester.widget<BloatTextButton>(cancel).onPressed, isNull);
      expect(attempt.writes, 0);
      await attempt.cancel();
      expect(attempt.cancelled, 0);
      attempt.exchanged.complete();
      attempt.stored.complete();
      await tester.pumpAndSettle();
      expect(signedIn, [attempt.result]);
      await tester.pumpWidget(const SizedBox());
    },
    variant: TargetPlatformVariant({
      TargetPlatform.windows,
      TargetPlatform.iOS,
      TargetPlatform.android,
    }),
  );

  genericTestWidgets(
    'browser cancellation before commit never opens an account',
    (tester) async {
      final attempt = GatedBrowserAttempt();
      final signedIn = <ChatBackend>[];
      await tester.pumpWidget(
        BloatApplication(
          home: LoginScreen(
            signIn: ({
              required homeserver,
              required username,
              required password,
            }) async => LoginResult(),
            browserAttempt: () => attempt,
            onSignedIn: signedIn.add,
          ),
        ),
      );
      await tester.ensureVisible(find.text('Continue in browser'));
      await tester.tap(find.text('Continue in browser'));
      await tester.pump();
      await tester.ensureVisible(find.text('Cancel browser sign-in'));
      await tester.tap(find.text('Cancel browser sign-in'));
      await tester.pump();
      attempt.authenticated.complete();
      await tester.pumpAndSettle();
      expect(attempt.cancelled, 1);
      expect(attempt.writes, 0);
      expect(signedIn, isEmpty);
      expect(find.text('Browser sign-in was cancelled.'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    },
    variant: TargetPlatformVariant({
      TargetPlatform.windows,
      TargetPlatform.iOS,
      TargetPlatform.android,
    }),
  );

  test(
    'revoked-account cleanup tries every owner and retries only failures',
    () async {
      var failCancel = true, failDelete = true;
      final calls = <String>[];
      final cleanup = LogoutCleanup([
        () async {
          calls.add('cancel');
          if (failCancel) throw StateError('cancel');
        },
        () async {
          calls.add('close');
        },
        () async {
          calls.add('dispose');
        },
        () async {
          calls.add('delete');
          if (failDelete) throw StateError('delete');
        },
      ]);
      await expectLater(cleanup.run(), throwsA(isA<LogoutCleanupFailure>()));
      expect(calls, ['cancel', 'close', 'dispose', 'delete']);
      failCancel = false;
      failDelete = false;
      await cleanup.run();
      expect(calls, [
        'cancel',
        'close',
        'dispose',
        'delete',
        'cancel',
        'delete',
      ]);
      await cleanup.run();
      expect(calls, hasLength(6));
    },
  );

  test('concurrent cleanup callers share one in-flight attempt', () async {
    final gate = Completer<void>();
    var calls = 0;
    final cleanup = LogoutCleanup([
      () async {
        calls++;
        await gate.future;
      },
    ]);
    final first = cleanup.run(), second = cleanup.run();
    expect(identical(first, second), isTrue);
    expect(calls, 1);
    gate.complete();
    await Future.wait([first, second]);
  });

  test('logout intent survives a restart and never opens a revoked native session', () async {
    final root = await Directory.systemTemp.createTemp('bloat-logout-');
    addTearDown(() => root.delete(recursive: true));
    final vault = RevokedVault();
    final marker = LogoutIntent(
      File('${root.path}/accounts/${vault.saved!.storeId}/logout.intent.v1'),
    );
    await marker.begin();
    await marker.revoked();
    LogoutCleanupFailure? failure;
    try {
      await NativeBackend.restore(vault: vault, storageRoot: root.path);
    } on LogoutCleanupFailure catch (error) {
      failure = error;
    }
    expect(failure, isNotNull);
    expect(failure!.retryCleanup, isNotNull);
    expect(await marker.exists, isTrue);
    expect(vault.saved, isNotNull);
    // A fresh restore reads the durable marker without loading the native SDK.
    vault.locked = false;
    expect(
      await NativeBackend.restore(vault: vault, storageRoot: root.path),
      isNull,
    );
    expect(await marker.exists, isFalse);
    expect(vault.saved, isNull);
  });

  test(
    'pending intent retries revocation before deleting credentials',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'bloat-logout-pending-',
      );
      addTearDown(() => root.delete(recursive: true));
      final file = File('${root.path}/intent');
      await LogoutIntent(file).begin();
      final calls = <String>[];
      var offline = true;
      Future<void> resume() => LogoutIntent(file).resume(
        revoke: () async {
          calls.add('revoke');
          if (offline) throw StateError('offline');
        },
        deleteCredentials: () async {
          calls.add('delete');
        },
      );
      await expectLater(resume(), throwsStateError);
      expect(calls, ['revoke']);
      expect(await file.exists(), isTrue);
      offline = false;
      await resume();
      expect(calls, ['revoke', 'revoke', 'delete']);
      expect(await file.exists(), isFalse);
    },
  );

  test('resumed sign-out archives the store key before deleting the active account', () async {
    final root = await Directory.systemTemp.createTemp('bloat-logout-archive-');
    addTearDown(() => root.delete(recursive: true));
    final vault = RevokedVault()..locked = false;
    final original = vault.saved!;
    final marker = LogoutIntent(
      File('${root.path}/accounts/${original.storeId}/logout.intent.v1'),
    );
    // A resumed pending sign-out has now revoked the token. The original
    // process may have quit before its key-archive write ever began.
    await marker.begin();
    await marker.revoked();
    expect(
      await NativeBackend.restore(vault: vault, storageRoot: root.path),
      isNull,
    );
    expect(vault.archived?.storeSecret, original.storeSecret);
    expect(vault.saved, isNull);
    expect(await marker.exists, isFalse);
  });

  test('failed key archival keeps resumed sign-out retryable', () async {
    final root = await Directory.systemTemp.createTemp(
      'bloat-logout-archive-retry-',
    );
    addTearDown(() => root.delete(recursive: true));
    final vault = RevokedVault()
      ..locked = false
      ..archiveLocked = true;
    final original = vault.saved!;
    final marker = LogoutIntent(
      File('${root.path}/accounts/${original.storeId}/logout.intent.v1'),
    );
    await marker.begin();
    await marker.revoked();
    LogoutCleanupFailure? failure;
    try {
      await NativeBackend.restore(vault: vault, storageRoot: root.path);
    } on LogoutCleanupFailure catch (error) {
      failure = error;
    }
    expect(failure, isNotNull);
    expect(vault.saved, same(original));
    expect(vault.deletes, 0);
    expect(await marker.exists, isTrue);
    vault.archiveLocked = false;
    await failure!.retryCleanup!();
    expect(vault.archived?.storeSecret, original.storeSecret);
    expect(vault.saved, isNull);
    expect(await marker.exists, isFalse);
  });

  test(
    'cleanup completion cannot remove intent while an owner still fails',
    () async {
      var fail = true, cleared = 0;
      final cleanup = LogoutCleanup(
        [
          () async {
            if (fail) throw StateError('owner');
          },
        ],
        onComplete: () async {
          cleared++;
        },
      );
      await expectLater(cleanup.run(), throwsA(isA<LogoutCleanupFailure>()));
      expect(cleared, 0);
      fail = false;
      await cleanup.run();
      await cleanup.run();
      expect(cleared, 1);
    },
  );

  genericTestWidgets('a cold cleanup failure retries without restoring chat', (
    tester,
  ) async {
    var retries = 0;
    await tester.pumpWidget(
      BloatApp(
        restoreSession: () async => throw LogoutCleanupFailure(
          retryCleanup: () async {
            retries++;
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(DesktopShell), findsNothing);
    expect(find.byType(LoginScreen), findsNothing);
    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();
    expect(retries, 1);
    expect(find.byType(LoginScreen), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  genericTestWidgets(
    'post-revocation failure leaves chat and retries cleanup before login',
    (tester) async {
      final backend = LogoutBackend();
      await tester.pumpWidget(BloatApp(initialBackend: backend));
      await tester.pumpAndSettle();
      await tester.runAsync(
        () => tester
            .widget<DesktopShell>(find.byType(DesktopShell))
            .onLogout()
            .timeout(const Duration(seconds: 10)),
      );
      await tester.pumpAndSettle();
      expect(backend.revoked, isTrue);
      expect(find.byType(DesktopShell), findsNothing);
      expect(find.byType(LoginScreen), findsNothing);
      expect(find.text(const LogoutCleanupFailure().message), findsOneWidget);
      await tester.tap(find.text('Retry'));
      await tester.pumpAndSettle();
      expect(find.byType(DesktopShell), findsNothing);
      expect(find.text(const LogoutCleanupFailure().message), findsOneWidget);
      backend.failCleanup = false;
      await tester.tap(find.text('Retry'));
      await tester.pumpAndSettle();
      expect(backend.logoutCalls, 3);
      expect(find.byType(LoginScreen), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
    },
  );

  genericTestWidgets('pre-revocation failure retains the live chat owner', (
    tester,
  ) async {
    final backend = LogoutBackend(failBeforeRevocation: true);
    await tester.pumpWidget(BloatApp(initialBackend: backend));
    await tester.pumpAndSettle();
    final shell = tester.widget<DesktopShell>(find.byType(DesktopShell));
    await expectLater(shell.onLogout(), throwsA(isA<ChatFailure>()));
    await tester.pumpAndSettle();
    expect(backend.revoked, isFalse);
    expect(
      tester.widget<DesktopShell>(find.byType(DesktopShell)).controller,
      same(shell.controller),
    );
    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
  });
}
