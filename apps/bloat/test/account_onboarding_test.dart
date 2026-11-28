import 'dart:async';

import 'package:bloat/app/glass_widgets.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/app/settings_panel.dart';
import 'package:bloat/core/account_backend.dart';
import 'package:bloat/core/account_navigation.dart';
import 'package:bloat/core/account_profile_backend.dart';
import 'package:bloat/core/appearance.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/features/account/account_panel.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'chat_controller_test.dart' show ControlledBackend;
import 'support/generic_platform.dart';

class _Account extends ControlledBackend
    implements AccountBackend, EncryptionSetupBackend, AccountProfileBackend {
  bool identity = false, verified = false, passwordRequired = false;
  bool canInitialize = false;
  String recovery = 'disabled';
  String name = 'Alice', device = 'Laptop';
  int recoveryCalls = 0, rotationCalls = 0, profileReads = 0;
  int profileNameWrites = 0;
  Uint8List? avatar;
  Object? profileFailure, setupFailure;
  Completer<void>? renameGate;
  final submittedPasswords = <String?>[];
  final restoredKeys = <String>[];
  @override
  final ValueNotifier<String?> accountWarning = ValueNotifier<String?>(null);

  @override
  Future<SecurityInfo> securityStatus() async => SecurityInfo(
    deviceId: 'DEVICE',
    verified: verified,
    recovery: recovery,
    backup: 'enabled',
    hasIdentity: identity,
    canInitialize: canInitialize,
  );
  @override
  Future<bool> initializeEncryption({String? password}) async {
    submittedPasswords.add(password);
    if (setupFailure case final error?) throw error;
    if (passwordRequired && password == null) return false;
    identity = true;
    verified = true;
    return true;
  }

  @override
  Future<String> enableRecovery() async {
    recoveryCalls++;
    recovery = 'enabled';
    return 'disposable recovery key';
  }

  @override
  Future<String> rotateRecoveryKey() async {
    rotationCalls++;
    return 'replacement recovery key';
  }

  @override
  Future<void> recoverKeys(String key) async => restoredKeys.add(key);
  @override
  Future<VerificationSession> requestVerification() =>
      throw UnimplementedError();
  @override
  Future<AccountProfile> accountProfile() async {
    profileReads++;
    if (profileFailure case final error?) throw error;
    return AccountProfile(
      displayName: name,
      deviceName: device,
      hasAvatar: false,
      managedAccount: false,
    );
  }

  @override
  Future<void> setProfileName(String value) async {
    profileNameWrites++;
    await renameGate?.future;
    name = value;
  }

  @override
  Future<void> setDeviceName(String value) async {
    device = value;
  }

  @override
  Future<void> setProfileAvatar(String mime, Uint8List bytes) async {
    avatar = bytes;
  }

  @override
  Future<String?> accountManagementUrl() async => null;
}

Future<void> _show(WidgetTester tester, _Account account) async {
  tester.view.physicalSize = const Size(1000, 1800);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  addTearDown(() async {
    await tester.pumpWidget(const SizedBox.shrink());
    account.accountWarning.dispose();
  });
  await tester.pumpWidget(
    BloatApplication(home: AccountPanel(backend: account)),
  );
  await tester.pumpAndSettle();
}

// Account actions remain busy while their modal prompt is open. Finish the
// route transition without waiting for that intentional progress animation.
Future<void> _pumpDialog(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 200));
  await tester.pump();
}

Future<void> _showNarrowSettings(
  WidgetTester tester,
  _Account account,
  double scale,
) async {
  tester.view.physicalSize = const Size(480, 420);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final controller = ChatController(account);
  final navigation = AccountNavigation()
    ..updateAccounts([
      AccountView(
        id: 'account',
        userId: account.userId,
        controller: controller,
      ),
    ]);
  final appearance = ValueNotifier(const AppearancePreferences());
  final unavailable = ValueNotifier<String?>(null);
  addTearDown(() async {
    await tester.pumpWidget(const SizedBox.shrink());
    navigation.dispose();
    appearance.dispose();
    unavailable.dispose();
    await controller.dispose();
    account.accountWarning.dispose();
  });
  await tester.pumpWidget(
    BloatApplication(
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context)
            .copyWith(textScaler: TextScaler.linear(scale)),
        child: child!,
      ),
      home: SettingsPanel(
        standalone: true,
        initialSection: SettingsSection.accounts,
        appearance: appearance,
        appearanceUnavailable: unavailable,
        onAppearanceChanged: (value) => appearance.value = value,
        navigation: navigation,
        notificationsForAccount: (_) => null,
        onDismiss: () {},
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  useGenericPlatform();
  genericTestWidgets(
    'resizing profile rows preserves focused draft and selection',
    (tester) async {
      final account = _Account();
      await _showNarrowSettings(tester, account, 1);
      tester.view.physicalSize = const Size(900, 720);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Profile and account…'));
      await tester.pumpAndSettle();
      final name = find.byKey(const ValueKey('profile-display-name'));
      final editable = find.descendant(
        of: name,
        matching: find.byType(EditableText),
      );
      await tester.ensureVisible(name);
      await tester.enterText(name, 'Alice revised');
      final input = tester.widget<EditableText>(editable);
      final focus = input.focusNode;
      const selection = TextSelection(baseOffset: 1, extentOffset: 5);
      input.controller.selection = selection;
      await tester.pump();
      expect(focus.hasFocus, isTrue);
      for (final size in [
        const Size(480, 620),
        const Size(380, 620),
        const Size(900, 720),
      ]) {
        tester.view.physicalSize = size;
        await tester.pumpAndSettle();
        final resized = tester.widget<EditableText>(editable);
        expect(resized.focusNode, same(focus));
        expect(focus.hasFocus, isTrue);
        expect(resized.controller.text, 'Alice revised');
        expect(resized.controller.selection, selection);
        expect(tester.takeException(), isNull);
      }
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      expect(account.name, 'Alice revised');
      expect(account.profileNameWrites, 1);
    },
  );

  for (final scale in [1.0, 1.5, 2.0]) {
    genericTestWidgets(
      'account setup remains usable at minimum Settings size, ${scale}x text',
      (tester) async {
        final account = _Account()..passwordRequired = true;
        await _showNarrowSettings(tester, account, scale);
        expect(tester.takeException(), isNull);
        await tester.tap(find.text('Profile and account…'));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        final device = find.byKey(const ValueKey('profile-device-name'));
        await tester.ensureVisible(device);
        await tester.enterText(device, 'Renamed laptop');
        await tester.pump();
        final rename = find.text('Rename this device');
        await tester.ensureVisible(rename);
        await tester.pumpAndSettle();
        expect(rename.hitTestable(), findsOneWidget);
        await tester.tap(rename);
        await tester.pumpAndSettle();
        expect(account.device, 'Renamed laptop');
        expect(tester.takeException(), isNull);
        await tester.ensureVisible(find.text('Hide profile and account'));
        await tester.tap(find.text('Hide profile and account'));
        await tester.pumpAndSettle();
        await tester.ensureVisible(find.text('Set up encryption'));
        await tester.tap(find.text('Set up encryption'));
        await _pumpDialog(tester);
        expect(find.text('Confirm encryption setup'), findsOneWidget);
        expect(tester.takeException(), isNull);
        expect(find.text('Cancel').hitTestable(), findsOneWidget);
        await tester.tap(find.text('Cancel'));
        await tester.pumpAndSettle();
        account.passwordRequired = false;
        await tester.tap(find.text('Set up encryption'));
        await _pumpDialog(tester);
        expect(find.text('Save your recovery key'), findsOneWidget);
        expect(tester.takeException(), isNull);
        final acknowledgement = find.text('I saved my recovery key');
        await tester.ensureVisible(acknowledgement);
        await _pumpDialog(tester);
        expect(acknowledgement.hitTestable(), findsOneWidget);
        await tester.tap(acknowledgement);
        await _pumpDialog(tester);
        final done = find.widgetWithText(BloatButton, 'Done').last;
        expect(done.hitTestable(), findsOneWidget);
        await tester.tap(done);
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        await tester.ensureVisible(find.text('Change recovery key'));
        await tester.tap(find.text('Change recovery key'));
        await _pumpDialog(tester);
        expect(tester.takeException(), isNull);
        expect(find.text('Cancel').hitTestable(), findsOneWidget);
        await tester.tap(find.text('Cancel'));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      },
    );
  }

  genericTestWidgets(
    'fresh account can establish identity and save recovery key',
    (tester) async {
      final account = _Account();
      await _show(tester, account);
      expect(find.text('Verify with another device'), findsNothing);
      await tester.tap(find.text('Set up encryption'));
      await _pumpDialog(tester);
      expect(account.submittedPasswords, [null]);
      expect(account.recoveryCalls, 1);
      expect(find.text('Save your recovery key'), findsOneWidget);
      expect(find.text('disposable recovery key'), findsOneWidget);
      final done = find.widgetWithText(BloatButton, 'Done');
      expect(tester.widget<BloatButton>(done).onPressed, isNull);
      await tester.tap(find.text('I saved my recovery key'));
      await _pumpDialog(tester);
      await tester.tap(done);
      await tester.pumpAndSettle();
      expect(find.text('This device is verified'), findsOneWidget);
      expect(find.text('Set up encryption'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  genericTestWidgets(
    'existing identity offers verification instead of replacement',
    (tester) async {
      final account = _Account()..identity = true;
      await _show(tester, account);
      expect(find.text('Set up encryption'), findsNothing);
      expect(find.text('Verify with another device'), findsOneWidget);
      expect(find.text('Restore existing keys'), findsOneWidget);
      expect(account.submittedPasswords, isEmpty);
    },
  );

  genericTestWidgets(
    'an interrupted owned identity upload offers setup completion',
    (tester) async {
      final account = _Account()
        ..identity = true
        ..canInitialize = true;
      await _show(tester, account);
      expect(find.text('Finish encryption setup'), findsOneWidget);
      await tester.tap(find.text('Finish encryption setup'));
      await _pumpDialog(tester);
      expect(account.submittedPasswords, [null]);
      expect(account.recoveryCalls, 1);
      expect(find.text('Save your recovery key'), findsOneWidget);
    },
  );

  genericTestWidgets('cancelled password confirmation leaves setup retryable', (
    tester,
  ) async {
    final account = _Account()..passwordRequired = true;
    await _show(tester, account);
    await tester.tap(find.text('Set up encryption'));
    await _pumpDialog(tester);
    expect(find.text('Confirm encryption setup'), findsOneWidget);
    expect(
      tester
          .widget<BloatButton>(
            find.widgetWithText(BloatButton, 'Set up encryption').last,
          )
          .onPressed,
      isNull,
    );
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(account.submittedPasswords, [null]);
    expect(account.recoveryCalls, 0);
    await tester.tap(find.text('Set up encryption'));
    await _pumpDialog(tester);
    final input = find.byWidgetPredicate(
      (widget) =>
          widget is BloatTextField && widget.label == 'Account password',
    );
    await tester.enterText(input, 'disposable-password');
    await tester.pump();
    await tester.tap(
      find.widgetWithText(BloatButton, 'Set up encryption').last,
    );
    await _pumpDialog(tester);
    expect(account.submittedPasswords, [null, null, 'disposable-password']);
    expect(account.recoveryCalls, 1);
    expect(find.text('disposable-password'), findsNothing);
    expect(find.text('Save your recovery key'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  genericTestWidgets(
    'setup failure preserves the action and exposes mapped failure',
    (tester) async {
      final account = _Account()
        ..setupFailure = const ChatFailure(
          'Account setup is temporarily unavailable.',
        );
      await _show(tester, account);
      await tester.tap(find.text('Set up encryption'));
      await tester.pumpAndSettle();
      expect(
        find.text('Account setup is temporarily unavailable.'),
        findsOneWidget,
      );
      expect(account.recoveryCalls, 0);
      expect(
        tester
            .widget<BloatButton>(
              find.widgetWithText(BloatButton, 'Set up encryption'),
            )
            .onPressed,
        isNotNull,
      );
    },
  );

  genericTestWidgets('recovery rotation requires explicit confirmation', (
    tester,
  ) async {
    final account = _Account()
      ..identity = true
      ..verified = true
      ..recovery = 'enabled';
    await _show(tester, account);
    await tester.tap(find.text('Change recovery key'));
    await _pumpDialog(tester);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(account.rotationCalls, 0);
    await tester.tap(find.text('Change recovery key'));
    await _pumpDialog(tester);
    await tester.tap(find.text('Change key'));
    await _pumpDialog(tester);
    expect(account.rotationCalls, 1);
    expect(find.text('replacement recovery key'), findsOneWidget);
  });

  genericTestWidgets('profile failure does not hide encryption controls', (
    tester,
  ) async {
    final account = _Account()
      ..profileFailure = const ChatFailure('Profile service unavailable.');
    await _show(tester, account);
    await tester.tap(find.text('Profile and account…'));
    await tester.pumpAndSettle();
    expect(find.text('Profile service unavailable.'), findsOneWidget);
    expect(find.text('Set up encryption'), findsOneWidget);
    account.profileFailure = null;
    await tester.tap(find.text('Retry profile'));
    await tester.pumpAndSettle();
    expect(find.text('Profile service unavailable.'), findsNothing);
    expect(find.text('Alice'), findsOneWidget);
  });

  genericTestWidgets('pending profile update prevents hiding its busy owner', (
    tester,
  ) async {
    final account = _Account()..renameGate = Completer<void>();
    await _show(tester, account);
    await tester.tap(find.text('Profile and account…'));
    await tester.pumpAndSettle();
    final input = find.byKey(const ValueKey('profile-display-name'));
    await tester.enterText(input, 'New name');
    await tester.pump();
    await tester.tap(find.text('Save display name'));
    await tester.pump();
    expect(
      tester
          .widget<BloatSecondaryButton>(
            find.widgetWithText(
              BloatSecondaryButton,
              'Hide profile and account',
            ),
          )
          .onPressed,
      isNull,
    );
    account.renameGate!.complete();
    await tester.pumpAndSettle();
    expect(account.name, 'New name');
    expect(
      tester
          .widget<BloatSecondaryButton>(
            find.widgetWithText(
              BloatSecondaryButton,
              'Hide profile and account',
            ),
          )
          .onPressed,
      isNotNull,
    );
    expect(tester.takeException(), isNull);
  });

  genericTestWidgets('saving display name preserves an unsaved device name', (
    tester,
  ) async {
    final account = _Account();
    await _show(tester, account);
    await tester.tap(find.text('Profile and account…'));
    await tester.pumpAndSettle();
    final name = find.byKey(const ValueKey('profile-display-name'));
    final device = find.byKey(const ValueKey('profile-device-name'));
    await tester.enterText(name, '  New display name  ');
    await tester.pump();
    await tester.enterText(device, 'Unsaved device name');
    await tester.pump();
    await tester.tap(find.text('Save display name'));
    await tester.pumpAndSettle();
    expect(account.name, 'New display name');
    expect(
      tester.widget<BloatTextField>(name).controller!.text,
      'New display name',
    );
    expect(find.text('Display name saved.'), findsOneWidget);
    expect(account.device, 'Laptop');
    expect(
      tester.widget<BloatTextField>(device).controller!.text,
      'Unsaved device name',
    );
  });

  genericTestWidgets(
    'failed refresh after saving can retry without losing another edit',
    (tester) async {
      final account = _Account();
      await _show(tester, account);
      await tester.tap(find.text('Profile and account…'));
      await tester.pumpAndSettle();
      final name = find.byKey(const ValueKey('profile-display-name'));
      final device = find.byKey(const ValueKey('profile-device-name'));
      await tester.enterText(name, 'Saved display name');
      await tester.pump();
      await tester.enterText(device, 'Unfinished device name');
      await tester.pump();
      account.profileFailure = const ChatFailure(
        'Profile refresh unavailable.',
      );
      await tester.tap(find.text('Save display name'));
      await tester.pumpAndSettle();
      expect(account.name, 'Saved display name');
      expect(account.profileNameWrites, 1);
      expect(find.text('Profile refresh unavailable.'), findsOneWidget);
      expect(find.text('Retry profile'), findsOneWidget);
      account.profileFailure = null;
      await tester.tap(find.text('Retry profile'));
      await tester.pumpAndSettle();
      expect(account.profileReads, 3);
      expect(account.profileNameWrites, 1);
      expect(find.text('Profile refresh unavailable.'), findsNothing);
      expect(
        tester.widget<BloatTextField>(name).controller!.text,
        'Saved display name',
      );
      expect(
        tester.widget<BloatTextField>(device).controller!.text,
        'Unfinished device name',
      );
      expect(
        tester
            .widget<BloatSecondaryButton>(
              find.widgetWithText(BloatSecondaryButton, 'Save display name'),
            )
            .onPressed,
        isNull,
      );
      expect(
        tester
            .widget<BloatSecondaryButton>(
              find.widgetWithText(BloatSecondaryButton, 'Rename this device'),
            )
            .onPressed,
        isNotNull,
      );
      expect(tester.takeException(), isNull);
    },
  );

  genericTestWidgets('profile only saves valid changes and accepts Enter', (
    tester,
  ) async {
    final account = _Account();
    await _show(tester, account);
    await tester.tap(find.text('Profile and account…'));
    await tester.pumpAndSettle();
    final name = find.byKey(const ValueKey('profile-display-name'));
    final device = find.byKey(const ValueKey('profile-device-name'));
    BloatSecondaryButton nameButton() => tester.widget(
      find.widgetWithText(BloatSecondaryButton, 'Save display name'),
    );
    BloatSecondaryButton deviceButton() => tester.widget(
      find.widgetWithText(BloatSecondaryButton, 'Rename this device'),
    );
    expect(nameButton().onPressed, isNull);
    expect(deviceButton().onPressed, isNull);
    await tester.enterText(name, '🦊' * 64);
    await tester.pump();
    expect(find.text('Use a shorter name.'), findsOneWidget);
    expect(nameButton().onPressed, isNull);
    await tester.enterText(device, '   ');
    await tester.pump();
    expect(find.text('Enter a device name.'), findsOneWidget);
    expect(deviceButton().onPressed, isNull);
    await tester.enterText(name, '  Alice on desktop  ');
    await tester.pump();
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(account.name, 'Alice on desktop');
    expect(nameButton().onPressed, isNull);
    expect(find.text('Display name saved.'), findsOneWidget);
  });

  genericTestWidgets(
    'recovery dialog scrolls and rejects blank input at large text',
    (tester) async {
      final account = _Account()..identity = true;
      await _showNarrowSettings(tester, account, 2);
      final restore = find.text('Restore existing keys');
      await tester.ensureVisible(restore);
      await tester.tap(restore);
      await _pumpDialog(tester);
      final action = find.widgetWithText(BloatButton, 'Restore keys');
      expect(tester.widget<BloatButton>(action).onPressed, isNull);
      expect(find.text('Cancel').hitTestable(), findsOneWidget);
      final field = find.byWidgetPredicate(
        (widget) =>
            widget is BloatTextField &&
            widget.label == 'Recovery key or passphrase',
      );
      await tester.ensureVisible(field);
      await tester.enterText(field, '   ');
      await tester.pump();
      expect(tester.widget<BloatButton>(action).onPressed, isNull);
      await tester.enterText(field, 'disposable recovery key');
      await tester.pump();
      await tester.tap(action);
      await tester.pumpAndSettle();
      expect(account.restoredKeys, ['disposable recovery key']);
      expect(find.text('Restore encryption keys'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  genericTestWidgets(
    'profile image picker reads and closes files from the current macOS window',
    (tester) async {
      const methods = MethodChannel('dev.slopbot.desktop_services/methods');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      int? requestedView;
      final picker = Completer<void>();
      final bytes = Uint8List.fromList([137, 80, 78, 71]);
      final closed = <String>[];
      var size = bytes.length;
      messenger.setMockMethodCallHandler(methods, (call) async {
        final args = call.arguments as Map;
        switch (call.method) {
          case 'files.pick':
            requestedView = args['viewId'] as int?;
            await picker.future;
            return [
              {
                'id': 'avatar',
                'name': 'image.png',
                'mime': 'image/png',
                'size': size,
              },
            ];
          case 'files.read':
            expect(args['length'], bytes.length);
            return bytes;
          case 'files.closeRead':
            closed.add(args['id'] as String);
            return null;
          default:
            fail('Unexpected file operation ${call.method}');
        }
      });
      addTearDown(() => messenger.setMockMethodCallHandler(methods, null));
      final account = _Account();
      await _show(tester, account);
      await tester.tap(find.text('Profile and account…'));
      await tester.pumpAndSettle();
      final chooser = find.text('Choose profile image');
      final viewId = View.of(tester.element(chooser)).viewId;
      await tester.tap(chooser);
      await tester.pump();
      expect(requestedView, viewId);
      picker.complete();
      await tester.pumpAndSettle();
      expect(account.avatar, bytes);
      expect(account.profileReads, 2);
      size = 4 * 1024 * 1024 + 1;
      await tester.tap(chooser);
      await tester.pumpAndSettle();
      expect(account.profileReads, 2);
      expect(closed, ['avatar', 'avatar']);
      expect(tester.takeException(), isNull);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );
}
