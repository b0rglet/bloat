import 'package:bloat/core/appearance.dart';
import 'package:bloat/core/maintenance_backend.dart';
import 'package:bloat/features/account/maintenance_panel.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glass/glass.dart';

class MaintenanceFake implements MaintenanceBackend {
  int clears = 0;
  final removals = <({String id, String? password})>[];
  bool passwordRequired = true;
  @override
  Future<MediaStorageInfo> mediaStorageUsage() async =>
      const MediaStorageInfo(bytes: 10485760, known: true);
  @override
  Future<MediaStorageInfo> clearDownloadedMedia() async {
    clears++;
    return const MediaStorageInfo(bytes: 1048576, known: true);
  }

  @override
  Future<List<AccountDeviceInfo>> accountDevices() async => [
    const AccountDeviceInfo(
      id: 'CURRENT',
      name: 'Bloat',
      current: true,
      trust: 'verified',
    ),
    if (!removals.any((r) => r.password != null) || passwordRequired)
      const AccountDeviceInfo(
        id: 'OTHER',
        name: 'Other Mac',
        current: false,
        trust: 'unverified',
      ),
  ];
  @override
  Future<bool> removeAccountDevice(String id, {String? password}) async {
    removals.add((id: id, password: password));
    if (password != null) {
      passwordRequired = false;
      return false;
    }
    return passwordRequired;
  }
}

Future<void> frames(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 350));
  await tester.pump();
}

Future<void> open(WidgetTester tester, Widget child) async {
  tester.view.physicalSize = const Size(900, 700);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    GlassTheme(
      data: bloatGlassTheme(const AppearancePreferences()),
      child: BloatApplication(
        theme: bloatTheme(Brightness.dark),
        home: CupertinoPageScaffold(child: child),
      ),
    ),
  );
  await frames(tester);
}

void main() {
  testWidgets(
    'media removal requires confirmation and updates measured usage',
    (tester) async {
      final backend = MaintenanceFake();
      await open(tester, StoragePanel(backend: backend));
      expect(find.text('Media storage: 10.0 MB'), findsOneWidget);
      await tester.tap(find.text('Clear downloaded media…'));
      await frames(tester);
      expect(backend.clears, 0);
      await tester.tap(find.text('Cancel'));
      await frames(tester);
      expect(backend.clears, 0);
      await tester.tap(find.text('Clear downloaded media…'));
      await frames(tester);
      await tester.tap(find.text('Clear media'));
      await frames(tester);
      expect(backend.clears, 1);
      expect(find.text('Media storage: 1.0 MB'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );
  testWidgets(
    'current device has no removal action; another device uses password challenge',
    (tester) async {
      final backend = MaintenanceFake();
      await open(tester, DevicesPanel(backend: backend));
      expect(find.byKey(const ValueKey('remove-device-CURRENT')), findsNothing);
      expect(find.text('Bloat · This device'), findsOneWidget);
      expect(find.text('Verified'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('remove-device-OTHER')));
      await frames(tester);
      expect(backend.removals, isEmpty);
      await tester.tap(find.text('Sign out device'));
      await frames(tester);
      expect(backend.removals.single.password, isNull);
      final input = find.byKey(const ValueKey('device-removal-password'));
      expect(tester.widget<BloatTextField>(input).obscureText, isTrue);
      expect(
        find.byType(BloatProgress),
        findsNothing,
        reason: 'Waiting for user authentication should not animate network progress.',
      );
      await tester.enterText(input, 'fixture-password');
      await tester.tap(find.text('Sign out device'));
      await frames(tester);
      expect(backend.removals.last, (
        id: 'OTHER',
        password: 'fixture-password',
      ));
      expect(find.text('Other Mac'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );
  testWidgets('cancelling password does not revoke device', (tester) async {
    final backend = MaintenanceFake();
    await open(tester, DevicesPanel(backend: backend));
    await tester.tap(find.byKey(const ValueKey('remove-device-OTHER')));
    await frames(tester);
    await tester.tap(find.text('Sign out device'));
    await frames(tester);
    await tester.tap(find.text('Cancel'));
    await frames(tester);
    expect(backend.removals.length, 1);
    expect(find.text('Other Mac'), findsOneWidget);
  });
}
