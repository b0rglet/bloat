import 'dart:io';
import 'dart:ui' as ui;

import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/app/glass_widgets.dart';
import 'package:bloat/app/settings_panel.dart';
import 'package:bloat/core/account_backend.dart';
import 'package:bloat/core/account_navigation.dart';
import 'package:bloat/core/account_profile_backend.dart';
import 'package:bloat/core/appearance.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/notification_coordinator.dart';
import 'package:bloat/platform/desktop_services.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'chat_controller_test.dart' show ControlledBackend;
import 'notification_coordinator_test.dart' show TestDesktop;

class _Account extends ControlledBackend
    implements AccountBackend, AccountProfileBackend {
  @override
  String get userId => '@alice:example.test';
  @override
  bool get isPreview => false;
  @override
  final ValueNotifier<String?> accountWarning = ValueNotifier<String?>(null);
  @override
  Future<SecurityInfo> securityStatus() async => const SecurityInfo(
    deviceId: 'MACBOOK',
    verified: true,
    recovery: 'enabled',
    backup: 'enabled',
    hasIdentity: true,
  );
  @override
  Future<AccountProfile> accountProfile() async => const AccountProfile(
    displayName: 'Alice',
    deviceName: 'MacBook Pro',
    hasAvatar: true,
    managedAccount: false,
  );
  @override
  Future<void> recoverKeys(String key) async {}
  @override
  Future<String> enableRecovery() async => throw UnimplementedError();
  @override
  Future<VerificationSession> requestVerification() async =>
      throw UnimplementedError();
  @override
  Future<void> setProfileName(String value) async {}
  @override
  Future<void> setDeviceName(String value) async {}
  @override
  Future<void> setProfileAvatar(String mime, Uint8List bytes) async {}
  @override
  Future<String?> accountManagementUrl() async => null;
}

Future<void>? _fontLoad;
Future<void> _loadFonts(WidgetTester tester) async {
  await tester.runAsync(
    () => _fontLoad ??= () async {
      for (final family in const [
        '.AppleSystemUIFont',
        '.SF UI Text',
        'CupertinoSystemText',
        'CupertinoSystemDisplay',
      ]) {
        final file = File('/System/Library/Fonts/SFNS.ttf');
        if (file.existsSync()) {
          await (FontLoader(family)..addFont(
                Future.value(ByteData.sublistView(file.readAsBytesSync())),
              ))
              .load();
        }
      }
      await (FontLoader('packages/cupertino_icons/CupertinoIcons')..addFont(
            rootBundle.load(
              'packages/cupertino_icons/assets/CupertinoIcons.ttf',
            ),
          ))
          .load();
    }(),
  );
}

Future<void> _capture(WidgetTester tester, GlobalKey key, String name) async {
  const enabled = bool.fromEnvironment('BLOAT_CAPTURE_SETTINGS');
  if (!enabled) return;
  const prefix = String.fromEnvironment(
    'BLOAT_SETTINGS_CAPTURE_PREFIX',
    defaultValue: 'current',
  );
  if (!RegExp(r'^[a-zA-Z0-9_-]+$').hasMatch(prefix)) {
    throw StateError('Invalid capture prefix');
  }
  await tester.pumpAndSettle();
  final boundary =
      key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  await tester.runAsync(() async {
    final directory = Directory('../../.tools/settings-polish')
      ..createSync(recursive: true);
    final image = await boundary.toImage(pixelRatio: 2);
    try {
      final bytes = (await image.toByteData(format: ui.ImageByteFormat.png))!;
      await File('${directory.path}/$prefix-$name.png')
          .writeAsBytes(bytes.buffer.asUint8List());
    } finally {
      image.dispose();
    }
  });
}

void main() {
  for (final (name, size, scale) in [
    ('wide', const Size(900, 720), 1.0),
    ('compact', const Size(760, 560), 1.0),
    ('narrow-2x', const Size(480, 620), 2.0),
  ]) {
    for (final section in SettingsSection.values) {
      testWidgets(
        'Settings ${section.name} remains usable at $name',
        (tester) async {
          tester.view.physicalSize = size;
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.resetPhysicalSize);
          addTearDown(tester.view.resetDevicePixelRatio);
          const capture = bool.fromEnvironment('BLOAT_CAPTURE_SETTINGS');
          if (capture) await _loadFonts(tester);
          final backend = _Account();
          final controller = ChatController(backend);
          final desktop = TestDesktop()
            ..current = const DesktopStatus(
              permission: 'authorized',
              preferences: NotificationPreferences(enabled: true),
            );
          final notifications = NotificationCoordinator(
            controller,
            desktop: desktop,
          );
          final navigation = AccountNavigation()
            ..updateAccounts([
              AccountView(
                id: 'alice',
                userId: backend.userId,
                controller: controller,
              ),
            ]);
          final appearance = ValueNotifier(
            const AppearancePreferences(palette: BloatPalette.dark),
          );
          final unavailable = ValueNotifier<String?>(null);
          final boundary = GlobalKey();
          addTearDown(() async {
            await tester.pumpWidget(const SizedBox.shrink());
            await notifications.dispose();
            await controller.dispose();
            await desktop.eventStream.close();
            navigation.dispose();
            appearance.dispose();
            unavailable.dispose();
            backend.accountWarning.dispose();
          });
          await tester.pumpWidget(
            BloatApplication(
              theme: BloatThemeData(
                glass: bloatGlassTheme(appearance.value),
                preferences: appearance.value,
              ),
              home: MediaQuery(
                data: MediaQueryData(
                  size: size,
                  textScaler: TextScaler.linear(scale),
                ),
                child: RepaintBoundary(
                  key: boundary,
                  child: SettingsPanel(
                    appearance: appearance,
                    appearanceUnavailable: unavailable,
                    onAppearanceChanged: (value) => appearance.value = value,
                    navigation: navigation,
                    notificationsForAccount: (_) => notifications,
                    initialSection: section,
                    standalone: true,
                    onDismiss: () {},
                  ),
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull);
          if (capture) {
            // Use real system font metrics for this visual check; the test font
            // deliberately has different glyph widths from the desktop UI.
            final label = tester.renderObject<RenderParagraph>(
              find.descendant(
                of: find.text('Appearance'),
                matching: find.byType(RichText),
              ),
            );
            final lines = label
                .getBoxesForSelection(
                  const TextSelection(baseOffset: 0, extentOffset: 10),
                )
                .map((box) => box.top)
                .toSet();
            expect(
              lines,
              hasLength(1),
              reason: 'Settings tab names should not break mid-word.',
            );
          }
          expect(
            find.byKey(const ValueKey('settings-done')).hitTestable(),
            findsOneWidget,
          );
          await _capture(tester, boundary, '${section.name}-$name-top');
          final lastSetting = switch (section) {
            SettingsSection.appearance => find.text('Reduce motion'),
            SettingsSection.accounts => find.text('Only highlighted messages'),
            SettingsSection.experimental => find.byKey(
              const ValueKey('experimental-thread-names'),
            ),
          };
          await tester.ensureVisible(lastSetting);
          await tester.pumpAndSettle();
          expect(lastSetting.hitTestable(), findsOneWidget);
          expect(
            find.byKey(const ValueKey('settings-done')).hitTestable(),
            findsOneWidget,
          );
          expect(tester.takeException(), isNull);
          await _capture(tester, boundary, '${section.name}-$name-bottom');
          if (section == SettingsSection.accounts) {
            final profile = find.text('Profile and account…');
            await tester.ensureVisible(profile);
            await tester.tap(profile);
            await tester.pumpAndSettle();
            expect(find.text('Display name'), findsOneWidget);
            expect(find.text('Rename this device'), findsOneWidget);
            expect(find.text(backend.userId), findsOneWidget);
            final field = tester.getRect(
              find.byKey(const ValueKey('profile-display-name')),
            );
            final action = tester.getRect(
              find.widgetWithText(BloatSecondaryButton, 'Save display name'),
            );
            if (scale == 1) {
              expect(action.left, greaterThan(field.right));
              expect(action.top, closeTo(field.top, 1));
            } else {
              expect(action.top, greaterThan(field.bottom));
              expect(field.width, greaterThanOrEqualTo(action.width));
            }
            expect(tester.takeException(), isNull);
            await _capture(tester, boundary, 'profile-$name');
          }
        },
        variant: TargetPlatformVariant(
          const bool.fromEnvironment('BLOAT_CAPTURE_SETTINGS')
              ? {TargetPlatform.macOS}
              : {
                  TargetPlatform.macOS,
                  TargetPlatform.windows,
                  TargetPlatform.linux,
                },
        ),
      );
    }
  }
}
