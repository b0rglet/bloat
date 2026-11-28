import 'dart:async';

import 'package:bloat/app/appearance_panel.dart';
import 'package:bloat/app/glass_widgets.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/app/settings_panel.dart';
import 'package:bloat/core/account_backend.dart';
import 'package:bloat/core/account_navigation.dart';
import 'package:bloat/core/appearance.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/features/account/account_panel.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glass/glass.dart';

import 'chat_controller_test.dart' show ControlledBackend;
import 'support/generic_platform.dart';

class _Account extends ControlledBackend implements AccountBackend {
  _Account(this.name);
  final String name;
  final replies = <Future<SecurityInfo>>[];
  @override
  String get userId => '@$name:test';
  @override
  final ValueNotifier<String?> accountWarning = ValueNotifier<String?>(null);
  SecurityInfo get security => SecurityInfo(
    deviceId: name.toUpperCase(),
    verified: true,
    recovery: 'enabled',
    backup: 'enabled',
    hasIdentity: true,
  );
  @override
  Future<SecurityInfo> securityStatus() async =>
      replies.isEmpty ? security : await replies.removeAt(0);
  @override
  Future<void> recoverKeys(String key) async {}
  @override
  Future<String> enableRecovery() async => throw UnimplementedError();
  @override
  Future<VerificationSession> requestVerification() async =>
      throw UnimplementedError();
}

class _Fixture {
  final first = _Account('first');
  final second = _Account('second');
  late final firstController = ChatController(first);
  late final secondController = ChatController(second);
  final navigation = AccountNavigation();
  final appearance = ValueNotifier(const AppearancePreferences());
  final appearanceUnavailable = ValueNotifier<String?>(null);
  final panelKey = GlobalKey<SettingsPanelState>();
  final navigatorKey = GlobalKey<NavigatorState>();

  List<AccountView> get accounts => [
    AccountView(id: 'first', userId: first.userId, controller: firstController),
    AccountView(
      id: 'second',
      userId: second.userId,
      controller: secondController,
    ),
  ];

  Future<void> open(
    WidgetTester tester, {
    SettingsSection section = SettingsSection.accounts,
    bool standalone = false,
    VoidCallback? onDismiss,
    ValueChanged<bool>? onBusyChanged,
  }) async {
    tester.view.physicalSize = const Size(760, 560);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    if (navigation.accounts.isEmpty) navigation.updateAccounts(accounts);
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      navigation.dispose();
      appearance.dispose();
      appearanceUnavailable.dispose();
      await firstController.dispose();
      await secondController.dispose();
      first.accountWarning.dispose();
      second.accountWarning.dispose();
    });
    Widget panel() => SettingsPanel(
      key: panelKey,
      appearance: appearance,
      appearanceUnavailable: appearanceUnavailable,
      onAppearanceChanged: (value) => appearance.value = value,
      navigation: navigation,
      notificationsForAccount: (_) => null,
      initialSection: section,
      standalone: standalone,
      onDismiss: onDismiss,
      onBusyChanged: onBusyChanged,
    );
    await tester.pumpWidget(
      BloatApplication(
        navigatorKey: navigatorKey,
        home: standalone
            ? panel()
            : Builder(
                builder: (context) => CupertinoPageScaffold(
                  child: Center(
                    child: BloatButton(
                      onPressed: () => showBloatDialog<void>(
                        context: context,
                        barrierDismissible: false,
                        builder: (_) => panel(),
                      ),
                      child: const Text('Open settings'),
                    ),
                  ),
                ),
              ),
      ),
    );
    if (!standalone) await tester.tap(find.text('Open settings'));
    await tester.pumpAndSettle();
  }
}

GlassSegmentedControl<SettingsSection> _sections(WidgetTester tester) =>
    tester.widget(find.byKey(const ValueKey('settings-section')));
BloatMenuButton<String> _accounts(WidgetTester tester) =>
    tester.widget(find.byKey(const ValueKey('settings-account')));
BloatButton _done(WidgetTester tester) =>
    tester.widget(find.byKey(const ValueKey('settings-done')));

Future<void> _select(WidgetTester tester, String id) async {
  await tester.tap(find.byKey(const ValueKey('settings-account')));
  await tester.pumpAndSettle();
  await tester.tap(find.byKey(ValueKey('settings-account-$id')));
  await tester.pumpAndSettle();
}

Future<void> _refresh(WidgetTester tester) async {
  final button = find.byWidgetPredicate(
    (widget) =>
        widget is BloatIconButton &&
        widget.tooltip == 'Refresh security status',
  );
  await tester.ensureVisible(button);
  await tester.tap(button);
}

void main() {
  useGenericPlatform();
  genericTestWidgets(
    'unavailable appearance removes controls and rejects a stale grouping callback',
    (tester) async {
      final fixture = _Fixture();
      await fixture.open(tester, section: SettingsSection.appearance);
      final previous = tester.widget<AppearanceContent>(
        find.byType(AppearanceContent),
      );
      fixture.appearanceUnavailable.value =
          'Saved preferences are unavailable.';
      // An input already queued before the rebuild cannot change shared state.
      previous.onGroupingChanged!(false);
      expect(fixture.navigation.grouped, isTrue);
      await tester.pumpAndSettle();
      expect(find.byType(AppearanceContent), findsNothing);
      expect(find.text('Saved preferences are unavailable.'), findsOneWidget);
      expect(_done(tester).onPressed, isNotNull);
      fixture.appearance.value = const AppearancePreferences(
        palette: BloatPalette.orange,
      );
      fixture.appearanceUnavailable.value = null;
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<AppearanceContent>(find.byType(AppearanceContent))
            .preferences
            .palette,
        BloatPalette.orange,
      );
    },
  );

  for (final standalone in [false, true]) {
    genericTestWidgets(
      'account removal clears child forms and preserves ${standalone ? 'standalone' : 'dialog'} Settings',
      (tester) async {
        final fixture = _Fixture();
        await fixture.open(tester, standalone: standalone);
        final nested = showBloatDialog<void>(
          context: tester.element(find.byType(SettingsPanel)),
          barrierDismissible: false,
          builder: (_) => const PopScope(
            canPop: false,
            child: BloatDialog(
              title: Text('Old account operation'),
              content: Text('This form must not outlive its account.'),
            ),
          ),
        );
        await tester.pumpAndSettle();
        fixture.navigation.updateAccounts([fixture.accounts.last]);
        await tester.pumpAndSettle();
        await nested;
        expect(find.text('Old account operation'), findsNothing);
        expect(find.byType(SettingsPanel), findsOneWidget);
        expect(find.text('Device SECOND'), findsOneWidget);
        expect(fixture.panelKey.currentState!.canDismiss, isTrue);
        expect(tester.takeException(), isNull);
      },
    );
  }

  genericTestWidgets(
    'standalone Settings fills its window and keeps navigation visible',
    (tester) async {
      final fixture = _Fixture();
      var dismissed = 0;
      await fixture.open(
        tester,
        section: SettingsSection.appearance,
        standalone: true,
        onDismiss: () => dismissed++,
      );
      expect(find.byType(BloatDialog), findsNothing);
      expect(find.byType(CupertinoPageScaffold), findsOneWidget);
      expect(tester.getSize(find.byType(SettingsPanel)), const Size(760, 560));
      final titleCount = defaultTargetPlatform == TargetPlatform.macOS
          ? findsNothing
          : findsOneWidget;
      expect(find.text('Settings').hitTestable(), titleCount);
      expect(
        find.byKey(const ValueKey('settings-section')).hitTestable(),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('settings-done')).hitTestable(),
        findsOneWidget,
      );
      await tester.ensureVisible(find.text('Reduce motion'));
      await tester.tap(find.text('Reduce motion'));
      await tester.pumpAndSettle();
      expect(fixture.appearance.value.reduceMotion, isTrue);
      expect(find.text('Settings').hitTestable(), titleCount);
      expect(
        find.byKey(const ValueKey('settings-section')).hitTestable(),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const ValueKey('settings-done')));
      expect(dismissed, 1);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      expect(dismissed, 2);
      expect(tester.takeException(), isNull);
    },
    variant: TargetPlatformVariant({
      TargetPlatform.macOS,
      TargetPlatform.windows,
      TargetPlatform.linux,
    }),
  );

  genericTestWidgets(
    'theme previews fit the default Mac Settings window and wrap when narrowed',
    (tester) async {
      await _Fixture().open(
        tester,
        section: SettingsSection.appearance,
        standalone: true,
      );
      tester.view.physicalSize = const Size(620, 740);
      await tester.pumpAndSettle();
      final first = find.text('Light'), last = find.text('Orange');
      expect(tester.getTopLeft(last).dy, tester.getTopLeft(first).dy);
      tester.view.physicalSize = const Size(460, 560);
      await tester.pumpAndSettle();
      expect(
        tester.getTopLeft(last).dy,
        greaterThan(tester.getTopLeft(first).dy),
      );
      expect(tester.takeException(), isNull);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );

  genericTestWidgets('in-app Settings keeps its heading on macOS', (
    tester,
  ) async {
    await _Fixture().open(tester);
    expect(find.byType(BloatDialog), findsOneWidget);
    expect(find.text('Settings').hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);
  }, variant: TargetPlatformVariant({TargetPlatform.macOS}));

  genericTestWidgets(
    'standalone requests preserve active chat and report busy changes after frames',
    (tester) async {
      final fixture = _Fixture();
      final busy = <bool>[];
      final phases = <SchedulerPhase>[];
      var dismissed = 0;
      await fixture.open(
        tester,
        standalone: true,
        onDismiss: () => dismissed++,
        onBusyChanged: (value) {
          phases.add(SchedulerBinding.instance.schedulerPhase);
          busy.add(value);
        },
      );
      final state = fixture.panelKey.currentState!;
      expect(state.canDismiss, isTrue);
      expect(state.requestSection(SettingsSection.accounts, 'second'), isTrue);
      await tester.pumpAndSettle();
      expect(find.text('Device SECOND'), findsOneWidget);
      expect(fixture.navigation.activeAccountId, 'first');
      expect(
        state.requestSection(SettingsSection.appearance, 'missing'),
        isFalse,
      );
      expect(_sections(tester).selected, SettingsSection.accounts);
      final gate = Completer<SecurityInfo>();
      fixture.second.replies.add(gate.future);
      final doneBefore = _done(tester).onPressed!;
      await _refresh(tester);
      expect(state.canDismiss, isFalse);
      expect(
        state.requestSection(SettingsSection.appearance, 'first'),
        isFalse,
      );
      doneBefore();
      expect(dismissed, 0);
      await tester.pump();
      expect(busy, [true]);

      fixture.navigation.updateAccounts([fixture.accounts.first]);
      expect(state.canDismiss, isTrue);
      expect(busy, [true]);
      await tester.pumpAndSettle();
      expect(busy, [true, false]);
      expect(phases, everyElement(SchedulerPhase.postFrameCallbacks));
      expect(find.text('Device FIRST'), findsOneWidget);
      gate.complete(fixture.second.security);
      await tester.pumpAndSettle();
      expect(busy, [true, false]);
      expect(state.requestSection(SettingsSection.appearance, null), isTrue);
      await tester.pumpAndSettle();
      expect(_sections(tester).selected, SettingsSection.appearance);
      await tester.tap(find.byKey(const ValueKey('settings-done')));
      expect(dismissed, 1);
      expect(tester.takeException(), isNull);
    },
  );

  genericTestWidgets(
    'child routes close before the standalone Settings window',
    (tester) async {
      final fixture = _Fixture();
      var dismissed = 0;
      await fixture.open(
        tester,
        standalone: true,
        onDismiss: () => dismissed++,
      );
      final state = fixture.panelKey.currentState!;
      final staleDone = _done(tester).onPressed!;
      final nested = showBloatDialog<void>(
        context: tester.element(find.byType(SettingsPanel)),
        barrierDismissible: false,
        builder: (_) => const BloatDialog(
          title: Text('Nested account operation'),
          content: Text('This form owns its own route.'),
        ),
      );
      await tester.pumpAndSettle();
      staleDone();
      expect(state.requestSection(SettingsSection.appearance, null), isFalse);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(dismissed, 0);
      expect(find.text('Nested account operation'), findsOneWidget);
      expect(await fixture.navigatorKey.currentState!.maybePop(), isTrue);
      await tester.pumpAndSettle();
      await nested;
      expect(find.text('Nested account operation'), findsNothing);
      expect(dismissed, 0);
      expect(state.canDismiss, isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      expect(dismissed, 1);
      expect(tester.takeException(), isNull);
    },
  );

  for (final section in SettingsSection.values) {
    genericTestWidgets(
      'idle Escape closes ${section.name} settings without background dismissal',
      (tester) async {
        final fixture = _Fixture();
        await fixture.open(tester, section: section);
        await tester.tapAt(const Offset(10, 10));
        await tester.pumpAndSettle();
        expect(find.byType(SettingsPanel), findsOneWidget);
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();
        expect(find.byType(SettingsPanel), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );
  }

  genericTestWidgets(
    'busy account work locks selection, dismissal and stale callbacks',
    (tester) async {
      final fixture = _Fixture();
      await fixture.open(tester);
      final gate = Completer<SecurityInfo>();
      fixture.first.replies.add(gate.future);
      final sectionBefore = _sections(tester).onChanged!;
      final accountBefore = _accounts(tester).onSelected!;
      final doneBefore = _done(tester).onPressed!;

      await _refresh(tester);
      sectionBefore(SettingsSection.appearance);
      accountBefore('second');
      doneBefore();
      await tester.pump();
      expect(_sections(tester).selected, SettingsSection.accounts);
      expect(_sections(tester).onChanged, isNull);
      expect(_accounts(tester).enabled, isFalse);
      expect(_done(tester).onPressed, isNull);
      expect(
        tester.widget<AccountContent>(find.byType(AccountContent)).backend,
        fixture.first,
      );
      await Navigator.of(tester.element(find.byType(SettingsPanel))).maybePop();
      await tester.pump();
      expect(find.byType(SettingsPanel), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(find.byType(SettingsPanel), findsOneWidget);

      gate.complete(fixture.first.security);
      await tester.pumpAndSettle();
      expect(_accounts(tester).enabled, isTrue);
      expect(_sections(tester).onChanged, isNotNull);
      expect(_done(tester).onPressed, isNotNull);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.byType(SettingsPanel), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  genericTestWidgets(
    'late security result cannot enter a different account pane',
    (tester) async {
      final fixture = _Fixture();
      final gate = Completer<SecurityInfo>();
      fixture.first.replies.add(gate.future);
      await fixture.open(tester);
      expect(find.text('Checking this device…'), findsOneWidget);
      await _select(tester, 'second');
      expect(find.text('Device SECOND'), findsOneWidget);
      expect(fixture.navigation.activeAccountId, 'first');

      gate.complete(fixture.first.security);
      await tester.pumpAndSettle();
      expect(find.text('Device SECOND'), findsOneWidget);
      expect(find.text('Device FIRST'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  genericTestWidgets(
    'removing a busy account releases settings for the surviving owner',
    (tester) async {
      final fixture = _Fixture();
      await fixture.open(tester);
      final gate = Completer<SecurityInfo>();
      fixture.first.replies.add(gate.future);
      await _refresh(tester);
      await tester.pump();
      expect(_done(tester).onPressed, isNull);

      fixture.navigation.updateAccounts([fixture.accounts.last]);
      await tester.pumpAndSettle();
      expect(find.text('Device SECOND'), findsOneWidget);
      expect(_done(tester).onPressed, isNotNull);
      gate.complete(fixture.first.security);
      await tester.pumpAndSettle();
      expect(find.text('Device SECOND'), findsOneWidget);
      expect(find.text('Device FIRST'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  genericTestWidgets(
    'unavailable accounts expose their status without live controls',
    (tester) async {
      final fixture = _Fixture();
      fixture.navigation.updateAccounts(const [
        AccountView(
          id: 'restoring',
          userId: '@restoring:test',
          restoring: true,
        ),
        AccountView(
          id: 'failed',
          userId: '@failed:test',
          error: 'Fixture account is offline.',
        ),
        AccountView(id: 'removing', userId: '@removing:test', removing: true),
      ]);
      await fixture.open(tester);
      expect(find.textContaining('Restoring this account'), findsOneWidget);
      expect(find.byType(AccountContent), findsNothing);
      await _select(tester, 'failed');
      expect(find.text('Fixture account is offline.'), findsOneWidget);
      expect(find.textContaining('not connected'), findsOneWidget);
      await _select(tester, 'removing');
      expect(
        find.textContaining('Account cleanup is in progress'),
        findsOneWidget,
      );
      fixture.navigation.updateAccounts([]);
      await tester.pumpAndSettle();
      expect(find.text('Sign in to manage account settings.'), findsOneWidget);
      expect(_done(tester).onPressed, isNotNull);
      expect(tester.takeException(), isNull);
    },
  );

  genericTestWidgets(
    'appearance controls follow external preferences in a compact dialog',
    (tester) async {
      final fixture = _Fixture();
      await fixture.open(tester, section: SettingsSection.appearance);
      expect(find.byType(BloatDialog), findsOneWidget);
      fixture.appearance.value = fixture.appearance.value.copyWith(
        showMessageDates: false,
        showMessageSeconds: false,
        clockFormat: ClockFormat.twelveHour,
      );
      await tester.pumpAndSettle();
      expect(find.text('Preview: 1:10 PM'), findsOneWidget);
      await tester.ensureVisible(find.text('Reduce motion'));
      await tester.tap(find.text('Reduce motion'));
      await tester.pumpAndSettle();
      expect(fixture.appearance.value.reduceMotion, isTrue);
      expect(
        find.byKey(const ValueKey('settings-done')).hitTestable(),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    },
  );
}
