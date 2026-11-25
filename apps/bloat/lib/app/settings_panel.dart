import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:glass/glass.dart';

import '../core/account_navigation.dart';
import '../core/appearance.dart';
import '../core/experimental_preferences.dart';
import '../core/chat_controller.dart';
import '../core/notification_coordinator.dart';
import '../core/mobile_push.dart';
import '../features/account/account_panel.dart';
import 'appearance_panel.dart';
import 'experimental_panel.dart';
import 'glass_widgets.dart';
import 'native_widgets.dart';
import 'mobile_layout.dart';
import 'mobile_side_navigation.dart';

part 'mobile_settings.dart';

enum SettingsSection { appearance, accounts, experimental }

class SettingsPanel extends StatefulWidget {
  const SettingsPanel({
    super.key,
    required this.appearance,
    required this.appearanceUnavailable,
    required this.onAppearanceChanged,
    required this.navigation,
    required this.notificationsForAccount,
    this.mobilePushForAccount,
    this.experimental,
    this.onExperimentalChanged,
    this.initialSection = SettingsSection.appearance,
    this.initialAccountId,
    this.standalone = false,
    this.openMobileSection = false,
    this.onDismiss,
    this.onBusyChanged,
  });

  final ValueListenable<AppearancePreferences> appearance;
  final ValueListenable<String?> appearanceUnavailable;
  final ValueChanged<AppearancePreferences> onAppearanceChanged;
  final ValueListenable<ExperimentalPreferences>? experimental;
  final ValueChanged<ExperimentalPreferences>? onExperimentalChanged;
  final AccountNavigation navigation;
  final NotificationCoordinator? Function(String id) notificationsForAccount;
  final MobilePushAccount? Function(String id)? mobilePushForAccount;
  final SettingsSection initialSection;
  final String? initialAccountId;
  final bool standalone, openMobileSection;
  final VoidCallback? onDismiss;
  final ValueChanged<bool>? onBusyChanged;

  @override
  SettingsPanelState createState() => SettingsPanelState();
}

class SettingsPanelState extends State<SettingsPanel> {
  late var _section = widget.initialSection;
  String? _accountId;
  (String, ChatController)? _contentIdentity;
  bool _busy = false;
  bool _reportedBusy = false;
  bool _busyNotificationScheduled = false;

  /// The window host checks this synchronously before closing its root route.
  bool get canDismiss => !_busy;
  SettingsSection get selectedSection => _section;
  String? get selectedAccountId => _accountId;

  /// Reuses the existing Settings window without changing chat navigation.
  bool requestSection(SettingsSection section, String? accountId) {
    if (!mounted ||
        _busy ||
        ModalRoute.of(context)?.isCurrent == false ||
        (accountId != null && widget.navigation.account(accountId) == null)) {
      return false;
    }
    setState(() {
      _section = section;
      if (accountId != null) _accountId = accountId;
      _updateAccount();
    });
    return true;
  }

  @override
  void initState() {
    super.initState();
    _accountId = widget.initialAccountId ?? widget.navigation.activeAccountId;
    _updateAccount();
    widget.navigation.addListener(_accountsChanged);
  }

  @override
  void didUpdateWidget(SettingsPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.navigation != widget.navigation) {
      oldWidget.navigation.removeListener(_accountsChanged);
      widget.navigation.addListener(_accountsChanged);
      _updateAccount();
    }
  }

  @override
  void dispose() {
    widget.navigation.removeListener(_accountsChanged);
    super.dispose();
  }

  void _updateAccount() {
    if (widget.navigation.account(_accountId) == null) {
      _accountId = widget.navigation.accounts.firstOrNull?.id;
    }
    final selected = widget.navigation.account(_accountId);
    final controller = selected?.removing == true ? null : selected?.controller;
    final identity = controller == null ? null : (selected!.id, controller);
    if (_contentIdentity != identity) {
      if (_contentIdentity != null) _clearPreviousAccountDialogs();
      _contentIdentity = identity;
      // A removed/replaced controller cannot keep this dialog locked or pass
      // its pending security result to another account's controls.
      _busy = false;
      _notifyBusyAfterFrame();
    }
  }

  void _clearPreviousAccountDialogs() {
    final route = ModalRoute.of(context);
    if (route == null) return;
    // Main chat remains usable in another window. Removing an account there
    // also invalidates its recovery/device forms in this Settings navigator.
    // Stop at this panel's route: the default dialog may sit above main chat.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !route.isActive) return;
      Navigator.of(context)
          .popUntil((candidate) => identical(candidate, route));
    });
  }

  void _accountsChanged() => setState(_updateAccount);

  void _selectAccount(String id) {
    if (_busy || widget.navigation.account(id) == null) return;
    setState(() {
      _accountId = id;
      _updateAccount();
    });
  }

  void _setBusy((String, ChatController) owner, bool busy) {
    if (!mounted || _contentIdentity != owner || _busy == busy) return;
    setState(() => _busy = busy);
    _notifyBusyAfterFrame();
  }

  void _notifyBusyAfterFrame() {
    if (_busyNotificationScheduled || _reportedBusy == _busy) return;
    _busyNotificationScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _busyNotificationScheduled = false;
      if (!mounted || _reportedBusy == _busy) return;
      _reportedBusy = _busy;
      widget.onBusyChanged?.call(_busy);
    });
  }

  void _dismiss() {
    // A stale Done callback must not dismiss a child security/storage dialog or
    // close its host window. The host handles native close through its Navigator.
    if (!canDismiss || ModalRoute.of(context)?.isCurrent == false) return;
    if (widget.onDismiss case final dismiss?) {
      dismiss();
    } else {
      unawaited(Navigator.of(context).maybePop());
    }
  }

  Widget _accountControls() {
    final selected = widget.navigation.account(_accountId);
    if (selected == null) {
      return const Text('Sign in to manage account settings.');
    }
    final identity = _contentIdentity;
    if (identity != null) {
      return AccountContent(
        key: ValueKey(identity),
        backend: identity.$2.backend,
        controller: identity.$2,
        notifications: widget.notificationsForAccount(selected.id),
        mobilePush: widget.mobilePushForAccount?.call(selected.id),
        onBusyChanged: (busy) => _setBusy(identity, busy),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        BloatSelectableText(selected.userId),
        const SizedBox(height: 12),
        if (selected.error case final error?) ...[
          Text(
            error,
            style: TextStyle(color: BloatTheme.of(context).colors.error),
          ),
          const SizedBox(height: 8),
        ],
        Text(
          selected.removing
              ? 'Account cleanup is in progress. Settings are unavailable until it finishes.'
              : selected.restoring
              ? 'Restoring this account… Settings will be available when it connects.'
              : 'This account is not connected. Settings will be available when it reconnects.',
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final accounts = widget.navigation.accounts;
    final selected = widget.navigation.account(_accountId);
    return PopScope(
      canPop: !_busy,
      child: CallbackShortcuts(
        bindings: {const SingleActivator(LogicalKeyboardKey.escape): _dismiss},
        child: Focus(
          autofocus: true,
          skipTraversal: true,
          child:
              widget.standalone && defaultTargetPlatform == TargetPlatform.iOS
              ? _mobilePage(accounts, selected)
              : widget.standalone
              ? CupertinoPageScaffold(
                  backgroundColor: BloatTheme.of(context).colors.background,
                  child: SafeArea(
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(24, 24, 24, 20),
                      child: Align(
                        alignment: Alignment.topCenter,
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 640),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              if (GlassTheme.platformOf(context) !=
                                  TargetPlatform.macOS) ...[
                                Text(
                                  'Settings',
                                  style: BloatTheme.of(context).text.title
                                      .copyWith(fontSize: 17),
                                ),
                                const SizedBox(height: 14),
                              ],
                              Expanded(child: _content(accounts, selected)),
                              const SizedBox(height: 12),
                              Align(
                                alignment: Alignment.centerRight,
                                child: _done(),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                )
              : BloatDialog(
                  title: const Text('Settings'),
                  content: SizedBox(
                    width: 540,
                    child: _content(accounts, selected),
                  ),
                  actions: [_done()],
                ),
        ),
      ),
    );
  }

  Widget _mobilePage(List<AccountView> accounts, AccountView? selected) =>
      _MobileSettingsWorkspace(
        section: _section,
        openSection: widget.openMobileSection,
        busy: _busy,
        onSection: (section) => setState(() => _section = section),
        onBack: _dismiss,
        onDestination: (destination) {
          if (canDismiss && ModalRoute.of(context)?.isCurrent == true) {
            Navigator.of(context).pop(destination);
          }
        },
        detail: _content(accounts, selected, mobile: true),
      );

  Widget _done() => BloatButton(
    key: const ValueKey('settings-done'),
    onPressed: _busy ? null : _dismiss,
    child: const Text('Done'),
  );

  Widget _content(
    List<AccountView> accounts,
    AccountView? selected, {
    bool mobile = false,
  }) => Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      if (!mobile) ...[
        Align(
          alignment: Alignment.center,
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxWidth: 480 * MediaQuery.textScalerOf(context).scale(13) / 13,
            ),
            child: GlassSegmentedControl<SettingsSection>(
              key: const ValueKey('settings-section'),
              semanticLabel: 'Settings section',
              segments: const {
                SettingsSection.appearance: Text('Appearance'),
                SettingsSection.accounts: Text('Accounts'),
                SettingsSection.experimental: Text('Experimental'),
              },
              selected: _section,
              onChanged: _busy
                  ? null
                  : (value) {
                      if (!_busy) setState(() => _section = value);
                    },
            ),
          ),
        ),
        const SizedBox(height: 20),
      ],
      if (_section == SettingsSection.accounts && accounts.length > 1) ...[
        DecoratedBox(
          decoration: BoxDecoration(
            color: BloatTheme.of(context).colors.surface,
            border: Border.all(
              color: BloatTheme.of(context).colors.border.withValues(alpha: .6),
              width: .5,
            ),
            borderRadius: BorderRadius.circular(7),
          ),
          child: BloatMenuButton<String>(
            key: const ValueKey('settings-account'),
            tooltip: 'Choose account',
            enabled: !_busy,
            onSelected: _selectAccount,
            itemBuilder: (_) => [
              for (final account in accounts)
                BloatMenuItem<String>(
                  value: account.id,
                  child: Text(
                    account.userId,
                    key: ValueKey('settings-account-${account.id}'),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
            ],
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    selected?.userId ?? 'Choose account',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                const SizedBox(width: 8),
                const Icon(CupertinoIcons.chevron_down, size: 14),
              ],
            ),
          ),
        ),
        const SizedBox(height: 16),
      ],
      Flexible(
        fit: widget.standalone ? FlexFit.tight : FlexFit.loose,
        child: SingleChildScrollView(
          key: ValueKey((_section, _accountId)),
          child: _section == SettingsSection.appearance
              ? ValueListenableBuilder<String?>(
                  valueListenable: widget.appearanceUnavailable,
                  builder: (_, reason, _) => reason != null
                      ? Text(reason)
                      : ValueListenableBuilder<AppearancePreferences>(
                          valueListenable: widget.appearance,
                          builder: (_, preferences, _) => AppearanceContent(
                            preferences: preferences,
                            onChanged: widget.onAppearanceChanged,
                            groupedConversations: widget.navigation.grouped,
                            onGroupingChanged:
                                defaultTargetPlatform != TargetPlatform.iOS &&
                                    widget.navigation.multiple
                                ? (value) {
                                    if (widget.appearanceUnavailable.value ==
                                        null) {
                                      widget.navigation.setGrouped(value);
                                    }
                                  }
                                : null,
                          ),
                        ),
                )
              : _section == SettingsSection.experimental
              ? ValueListenableBuilder<String?>(
                  valueListenable: widget.appearanceUnavailable,
                  builder: (_, reason, _) => reason != null
                      ? Text(reason)
                      : widget.experimental == null
                      ? const ExperimentalContent(
                          preferences: ExperimentalPreferences(),
                          onChanged: null,
                        )
                      : ValueListenableBuilder<ExperimentalPreferences>(
                          valueListenable: widget.experimental!,
                          builder: (_, preferences, _) => ExperimentalContent(
                            preferences: preferences,
                            onChanged: widget.onExperimentalChanged,
                          ),
                        ),
                )
              : _accountControls(),
        ),
      ),
    ],
  );
}
