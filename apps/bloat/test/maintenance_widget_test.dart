import 'dart:async';

import 'package:bloat/core/appearance.dart';
import 'package:bloat/core/maintenance_backend.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/features/account/maintenance_panel.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/app/glass_widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glass/glass.dart';

class MaintenanceFake implements MaintenanceBackend {
  int clears = 0;
  final begins = <String>[];
  final attempts = <RemovalFake>[];
  bool passwordRequired = true;
  bool removed = false;
  Object? beginError, submitError, devicesError;
  Future<List<AccountDeviceInfo>>? nextDevices;
  Completer<void>? beginGate, submitGate;
  @override
  Future<MediaStorageInfo> mediaStorageUsage() async =>
      const MediaStorageInfo(bytes: 10485760, known: true);
  @override
  Future<MediaStorageInfo> clearDownloadedMedia() async {
    clears++;
    return const MediaStorageInfo(bytes: 1048576, known: true);
  }

  @override
  Future<List<AccountDeviceInfo>> accountDevices() async {
    final pending = nextDevices;
    nextDevices = null;
    if (pending != null) return await pending;
    if (devicesError case final error?) throw error;
    return [
      const AccountDeviceInfo(
        id: 'CURRENT',
        name: 'Bloat',
        current: true,
        trust: 'verified',
      ),
      if (!removed)
        const AccountDeviceInfo(
          id: 'OTHER',
          name: 'Other Mac',
          current: false,
          trust: 'unverified',
        ),
    ];
  }

  @override
  Future<DeviceRemovalAttempt?> beginDeviceRemoval(String id) async {
    begins.add(id);
    await beginGate?.future;
    if (beginError case final error?) throw error;
    if (!passwordRequired) {
      removed = true;
      return null;
    }
    final attempt = RemovalFake(this);
    attempts.add(attempt);
    return attempt;
  }
}

class PagedMaintenanceFake extends MaintenanceFake
    implements PagedDevicesBackend {
  final cursors = <String?>[];
  Future<AccountDevicePage>? nextPage;
  @override
  Future<AccountDevicePage> accountDevicesPage({String? from}) async {
    cursors.add(from);
    final pending = nextPage;
    nextPage = null;
    if (pending != null) return await pending;
    final start = from == null ? 0 : int.parse(from);
    final end = (start + 200).clamp(0, 605);
    return AccountDevicePage(
      devices: [
        for (var i = start; i < end; i++)
          AccountDeviceInfo(
            id: 'DEVICE-$i',
            name: 'Computer $i',
            current: i == 0,
            trust: 'verified',
          ),
      ],
      total: 605,
      nextCursor: end == 605 ? null : '$end',
    );
  }
}

class RemovalFake implements DeviceRemovalAttempt {
  RemovalFake(this.backend);
  final MaintenanceFake backend;
  final passwords = <String>[];
  bool consumed = false, disposed = false;
  int disposals = 0;

  @override
  Future<void> submitPassword(String password) async {
    if (consumed || disposed) throw StateError('Attempt already ended');
    consumed = true;
    passwords.add(password);
    await backend.submitGate?.future;
    if (disposed) throw const ChatFailure('Attempt was disposed');
    if (backend.submitError case final error?) throw error;
    backend.removed = true;
  }

  @override
  void dispose() {
    if (disposed) return;
    disposed = true;
    disposals++;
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

Future<void> beginRemoval(WidgetTester tester) async {
  await tester.tap(find.byKey(const ValueKey('remove-device-OTHER')));
  await frames(tester);
  await tester.tap(find.text('Sign out device'));
  await frames(tester);
}

Future<void> submitPassword(WidgetTester tester) async {
  await tester.enterText(
    find.byKey(const ValueKey('device-removal-password')),
    'fixture-password',
  );
  await tester.tap(find.text('Sign out device'));
  await frames(tester);
}

void main() {
  testWidgets(
    'every device remains browsable beyond the old 512-device cutoff',
    (tester) async {
      final backend = PagedMaintenanceFake();
      await open(tester, DevicesPanel(backend: backend));
      for (var i = 0; i < 3; i++) {
        await tester.tap(find.text('Next'));
        await frames(tester);
      }
      expect(backend.cursors, [null, '200', '400', '600']);
      expect(find.text('Computer 600'), findsOneWidget);
      expect(find.text('Computer 604'), findsOneWidget);
      expect(find.text('Next'), findsNothing);
      await tester.tap(find.text('Previous'));
      await frames(tester);
      expect(find.text('Computer 400'), findsOneWidget);
    },
  );
  testWidgets('refresh supersedes a pending device page', (tester) async {
    final backend = PagedMaintenanceFake();
    await open(tester, DevicesPanel(backend: backend));
    final oldPage = Completer<AccountDevicePage>();
    addTearDown(() {
      if (!oldPage.isCompleted) {
        oldPage.complete(const AccountDevicePage(devices: [], total: 0));
      }
    });
    backend.nextPage = oldPage.future;
    await tester.tap(find.text('Next'));
    await frames(tester);
    expect(find.text('Computer 0 · This device'), findsOneWidget);
    await tester.tap(find.text('Refresh'));
    await frames(tester);
    oldPage.complete(
      const AccountDevicePage(
        devices: [
          AccountDeviceInfo(
            id: 'STALE',
            name: 'Old page',
            current: false,
            trust: 'unverified',
          ),
        ],
        total: 605,
        nextCursor: '400',
      ),
    );
    await frames(tester);
    expect(backend.cursors, [null, '200', null]);
    expect(find.text('Old page'), findsNothing);
    expect(find.text('Computer 0 · This device'), findsOneWidget);
    expect(find.byType(BloatProgress), findsNothing);
    await tester.tap(find.text('Next'));
    await frames(tester);
    expect(backend.cursors.last, '200');
    expect(find.text('Computer 200'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('cancelling removal abandons an older refresh spinner', (
    tester,
  ) async {
    final backend = MaintenanceFake();
    await open(tester, DevicesPanel(backend: backend));
    final old = Completer<List<AccountDeviceInfo>>();
    addTearDown(() {
      if (!old.isCompleted) old.complete([]);
    });
    backend.nextDevices = old.future;
    await tester.tap(find.text('Refresh'));
    await frames(tester);
    await tester.tap(find.byKey(const ValueKey('remove-device-OTHER')));
    await frames(tester);
    await tester.tap(find.text('Cancel'));
    await frames(tester);
    expect(backend.begins, isEmpty);
    expect(find.text('Other Mac'), findsOneWidget);
    expect(find.byType(BloatProgress), findsNothing);
    old.completeError(const ChatFailure('Abandoned refresh failed.'));
    await frames(tester);
    expect(find.text('Abandoned refresh failed.'), findsNothing);
    expect(find.text('Other Mac'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
  const staleDevice = AccountDeviceInfo(
    id: 'STALE',
    name: 'Old snapshot',
    current: false,
    trust: 'unverified',
  );
  const latestDevice = AccountDeviceInfo(
    id: 'LATEST',
    name: 'Latest snapshot',
    current: false,
    trust: 'unverified',
  );
  const oldFailure = ChatFailure('Old request failed.');
  const latestFailure = ChatFailure('Latest request failed.');
  for (final oldFails in [false, true]) {
    for (final oldFirst in [false, true]) {
      testWidgets(
        'older refresh ${oldFails ? 'failure' : 'success'} ${oldFirst ? 'before' : 'after'} newer ${oldFails ? 'success' : 'failure'} is ignored',
        (tester) async {
          final backend = MaintenanceFake();
          await open(tester, DevicesPanel(backend: backend));
          final old = Completer<List<AccountDeviceInfo>>();
          final latest = Completer<List<AccountDeviceInfo>>();
          addTearDown(() {
            if (!old.isCompleted) old.complete([]);
            if (!latest.isCompleted) latest.complete([]);
          });
          backend.nextDevices = old.future;
          await tester.tap(find.text('Refresh'));
          await frames(tester);
          backend.nextDevices = latest.future;
          await tester.tap(find.text('Refresh'));
          await frames(tester);
          expect(
            tester
                .widget<BloatTextButton>(
                  find.widgetWithText(BloatTextButton, 'Done'),
                )
                .onPressed,
            isNotNull,
          );
          void finishOld() => oldFails
              ? old.completeError(oldFailure)
              : old.complete([staleDevice]);
          void finishLatest() => oldFails
              ? latest.complete([latestDevice])
              : latest.completeError(latestFailure);
          if (oldFirst) {
            finishOld();
            await frames(tester);
            expect(find.text('Other Mac'), findsOneWidget);
            expect(find.text('Old snapshot'), findsNothing);
            expect(find.text(oldFailure.message), findsNothing);
            finishLatest();
          } else {
            finishLatest();
            await frames(tester);
            finishOld();
          }
          await frames(tester);
          expect(find.text('Old snapshot'), findsNothing);
          expect(find.text(oldFailure.message), findsNothing);
          expect(
            find.text('Latest snapshot'),
            oldFails ? findsOneWidget : findsNothing,
          );
          expect(
            find.text(latestFailure.message),
            oldFails ? findsNothing : findsOneWidget,
          );
          expect(
            find.text('Other Mac'),
            oldFails ? findsNothing : findsOneWidget,
          );
          expect(tester.takeException(), isNull);
        },
      );
    }
  }

  for (final oldFails in [false, true]) {
    for (final duringRemoval in [false, true]) {
      testWidgets(
        'pre-removal refresh ${oldFails ? 'failure' : 'success'} ${duringRemoval ? 'during' : 'after'} removal is ignored',
        (tester) async {
          final backend = MaintenanceFake()..passwordRequired = false;
          final previous = await backend.accountDevices();
          await open(tester, DevicesPanel(backend: backend));
          final old = Completer<List<AccountDeviceInfo>>();
          addTearDown(() {
            if (!old.isCompleted) old.complete([]);
          });
          backend.nextDevices = old.future;
          await tester.tap(find.text('Refresh'));
          await frames(tester);
          final removal = duringRemoval ? Completer<void>() : null;
          addTearDown(() {
            if (removal != null && !removal.isCompleted) removal.complete();
          });
          backend.beginGate = removal;
          await beginRemoval(tester);
          expect(backend.begins, ['OTHER']);
          if (!duringRemoval) expect(find.text('Other Mac'), findsNothing);
          if (oldFails) {
            old.completeError(oldFailure);
          } else {
            old.complete([...previous, staleDevice]);
          }
          await frames(tester);
          expect(find.text('Old snapshot'), findsNothing);
          expect(find.text(oldFailure.message), findsNothing);
          if (duringRemoval) {
            expect(find.text('Other Mac'), findsOneWidget);
            removal!.complete();
            await frames(tester);
          }
          expect(find.text('Other Mac'), findsNothing);
          expect(find.text('Bloat · This device'), findsOneWidget);
          expect(backend.removed, isTrue);
          expect(tester.takeException(), isNull);
        },
      );
    }
  }

  for (final firstLoadFails in [false, true]) {
    testWidgets(
      'successful device Refresh clears ${firstLoadFails ? 'initial load' : 'refresh'} failure',
      (tester) async {
        const failure = ChatFailure('Device list request failed.');
        final backend = MaintenanceFake()
          ..devicesError = firstLoadFails ? failure : null;
        await open(tester, DevicesPanel(backend: backend));
        if (!firstLoadFails) {
          expect(find.text('Other Mac'), findsOneWidget);
          backend.devicesError = failure;
          await tester.tap(find.text('Refresh'));
          await frames(tester);
        }
        expect(find.text(failure.message), findsOneWidget);
        expect(
          find.text('Other Mac'),
          firstLoadFails ? findsNothing : findsOneWidget,
        );
        expect(
          find.text('Device list unavailable'),
          firstLoadFails ? findsOneWidget : findsNothing,
        );

        // A new successful response can also change the list (for example,
        // another client has removed a device). Keep the previous rows only
        // while the request is failing.
        backend
          ..devicesError = null
          ..removed = true;
        await tester.tap(find.text('Refresh'));
        await frames(tester);
        expect(find.text('Bloat · This device'), findsOneWidget);
        expect(find.text('Other Mac'), findsNothing);
        expect(find.text('Device list unavailable'), findsNothing);
        expect(find.text(failure.message), findsNothing);
        expect(backend.begins, isEmpty);
        expect(tester.takeException(), isNull);
      },
    );
  }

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
      expect(backend.begins, isEmpty);
      await tester.tap(find.text('Sign out device'));
      await frames(tester);
      expect(backend.begins, ['OTHER']);
      expect(backend.attempts.single.passwords, isEmpty);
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
      expect(backend.attempts.single.passwords, ['fixture-password']);
      expect(backend.attempts.single.disposals, 1);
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
    expect(backend.begins, ['OTHER']);
    expect(backend.attempts.single.passwords, isEmpty);
    expect(backend.attempts.single.disposals, 1);
    expect(find.text('Other Mac'), findsOneWidget);
  });

  testWidgets('removal without a password completes without an attempt', (
    tester,
  ) async {
    final backend = MaintenanceFake()..passwordRequired = false;
    await open(tester, DevicesPanel(backend: backend));
    await beginRemoval(tester);
    expect(backend.begins, ['OTHER']);
    expect(backend.attempts, isEmpty);
    expect(find.text('Confirm your password'), findsNothing);
    expect(find.text('Other Mac'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'failed password releases its attempt and retry begins a new one',
    (tester) async {
      final backend = MaintenanceFake()
        ..submitError = const ChatFailure('Synthetic password rejection');
      await open(tester, DevicesPanel(backend: backend));
      await beginRemoval(tester);
      final failed = backend.attempts.single;
      await submitPassword(tester);
      expect(find.text('Synthetic password rejection'), findsOneWidget);
      expect(find.text('Other Mac'), findsOneWidget);
      expect(failed.disposals, 1);

      backend.submitError = null;
      await beginRemoval(tester);
      expect(backend.begins, ['OTHER', 'OTHER']);
      expect(backend.attempts, hasLength(2));
      expect(backend.attempts.last, isNot(same(failed)));
      await submitPassword(tester);
      expect(failed.passwords, ['fixture-password']);
      expect(backend.attempts.last.passwords, ['fixture-password']);
      expect(backend.attempts.last.disposals, 1);
      expect(find.text('Other Mac'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('unmount releases an attempt while its password prompt is open', (
    tester,
  ) async {
    final backend = MaintenanceFake();
    await open(tester, DevicesPanel(backend: backend));
    await beginRemoval(tester);
    final attempt = backend.attempts.single;
    expect(attempt.disposed, isFalse);
    await tester.pumpWidget(const SizedBox());
    expect(attempt.disposals, 1);
    expect(attempt.passwords, isEmpty);
    await frames(tester);
    expect(attempt.disposals, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('an attempt returned after unmount is immediately released', (
    tester,
  ) async {
    final backend = MaintenanceFake()..beginGate = Completer<void>();
    await open(tester, DevicesPanel(backend: backend));
    await beginRemoval(tester);
    expect(backend.begins, ['OTHER']);
    expect(backend.attempts, isEmpty);
    await tester.pumpWidget(const SizedBox());
    backend.beginGate!.complete();
    await frames(tester);
    expect(backend.attempts.single.disposals, 1);
    expect(backend.attempts.single.passwords, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'unmount releases an in-flight password attempt without an uncaught error',
    (tester) async {
      final backend = MaintenanceFake()..submitGate = Completer<void>();
      await open(tester, DevicesPanel(backend: backend));
      await beginRemoval(tester);
      await submitPassword(tester);
      final attempt = backend.attempts.single;
      expect(attempt.passwords, ['fixture-password']);
      await tester.pumpWidget(const SizedBox());
      expect(attempt.disposals, 1);
      backend.submitGate!.complete();
      await frames(tester);
      expect(attempt.disposals, 1);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'begin and submit exceptions leave removal usable and release ownership',
    (tester) async {
      final backend = MaintenanceFake()
        ..beginError = StateError('Synthetic begin failure');
      await open(tester, DevicesPanel(backend: backend));
      await beginRemoval(tester);
      expect(
        find.text('Could not complete this action. Try again.'),
        findsOneWidget,
      );
      expect(backend.attempts, isEmpty);

      backend
        ..beginError = null
        ..submitError = StateError('Synthetic submit failure');
      await beginRemoval(tester);
      await submitPassword(tester);
      expect(
        find.text('Could not complete this action. Try again.'),
        findsOneWidget,
      );
      expect(backend.attempts.single.disposals, 1);
      expect(find.text('Other Mac'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'one removal flow owns confirmation and cancellation creates no attempt',
    (tester) async {
      final backend = MaintenanceFake();
      await open(tester, DevicesPanel(backend: backend));
      final action = tester
          .widget<BloatTextButton>(
            find.byKey(const ValueKey('remove-device-OTHER')),
          )
          .onPressed!;
      action();
      action();
      await frames(tester);
      expect(find.text('Sign out this device?'), findsOneWidget);
      expect(find.byType(BloatProgress), findsNothing);
      await tester.tap(find.text('Cancel'));
      await frames(tester);
      expect(backend.begins, isEmpty);
      await beginRemoval(tester);
      expect(backend.begins, ['OTHER']);
      await tester.tap(find.text('Cancel'));
      await frames(tester);
      expect(backend.attempts.single.disposals, 1);
      expect(tester.takeException(), isNull);
    },
  );
}
