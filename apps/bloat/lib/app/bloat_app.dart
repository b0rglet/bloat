import 'account_navigation_scope.dart';
import 'appearance_updates.dart';
import '../core/conversation_cache.dart';
import '../core/warm_rooms_backend.dart';
import '../core/message_history_backend.dart';
import '../core/appearance.dart';
import '../core/experimental_preferences.dart';
import 'glass_widgets.dart';

import 'dart:async';
import 'dart:ui' show AppExitResponse;

import 'package:flutter/services.dart';
import 'package:fold_layout/fold_layout.dart';
import 'package:flutter/foundation.dart';
import 'package:desktop_services/desktop_services.dart' as os;
import 'package:glass/glass.dart' show GlassThemeData;

import 'native_widgets.dart';
import 'quit_coordinator.dart';
import 'connected_account.dart';
import 'conversation_route_observer.dart';
import 'settings_panel.dart';
import 'mobile_side_navigation.dart';
import 'app_windows.dart';
import 'beta_notice.dart';
import 'preferences_writer.dart';

import '../core/chat_backend.dart';
import '../core/account_backend.dart';
import '../core/account_lifecycle.dart';
import '../core/account_navigation.dart';
import '../core/chat_controller.dart';
import '../core/models.dart';
import '../core/native_backend.dart';
import '../core/mobile_push.dart';
import '../core/native_history_archive.dart';
import '../core/maintenance_backend.dart';
import '../features/search/cached_search_dialog.dart';
import '../core/preview_backend.dart';
import '../core/notification_coordinator.dart';
import '../core/notification_router.dart';
import '../features/auth/login_screen.dart';
import '../features/about/licenses_panel.dart';
import '../platform/about_menu.dart';
import '../platform/settings_menu.dart';
import '../platform/desktop_shortcuts.dart';
import '../platform/account_registry.dart';
import '../platform/app_preferences.dart';
import '../platform/session_vault.dart';
import '../platform/desktop_services.dart';
import '../platform/quit_presentation.dart';
import '../platform/time_zones.dart';
import '../core/profile_time_zones.dart';
import '../core/time_zone_sharing.dart';
import 'desktop_shell.dart';
import 'mobile_shell.dart';
import 'mobile_layout.dart';
import '../platform/mobile_platform.dart';

class BloatApp extends StatefulWidget {
  const BloatApp({
    super.key,
    this.showBetaNotice = false,
    this.initialBackend,
    this.initialBackends = const [],
    this.restoreSession,
    this.loadAccounts,
    this.loadArchives,
    this.preferencesStore,
    this.signIn,
    this.browserAttempt,
    this.desktopServices = const DesktopServices(),
    this.quitPresentation = const QuitPresentation(),
    this.windows,
  });
  final bool showBetaNotice;
  final ChatBackend? initialBackend;
  final List<ChatBackend> initialBackends;
  final Future<ChatBackend?> Function()? restoreSession;
  final Future<List<AccountRestoreRequest>> Function()? loadAccounts;
  final Future<List<ArchivedHistoryBackend>> Function()? loadArchives;
  final AppPreferencesStore? preferencesStore;
  final SignIn? signIn;
  final BrowserLoginAttempt Function()? browserAttempt;
  final DesktopServices desktopServices;
  final QuitPresentation quitPresentation;
  final AppWindows? windows;

  @override
  State<BloatApp> createState() => _BloatAppState();
}

class _BloatAppState extends State<BloatApp> with WidgetsBindingObserver {
  static const _mobileSettingsRoute = 'mobile-settings';
  MobilePushService? _mobilePush;
  final _pushAccounts = <String, MobilePushAccount>{};
  ({MobilePushTarget target, int intent, Map<String, (int, int)> interactions})?
  _pendingPush;
  int _mobileReveal = 0;
  ({String account, int intent})? _revealedPush;
  int _pushTapSequence = 0;

  // A cold tap can precede every restored account. Automatic selections and
  // restored drafts leave both revisions at zero. Only user work counts.
  Map<String, (int, int)> get _mobileInteractions => {
    for (final account in _accounts.values)
      if (account.controller.navigationIntent != 0 ||
          account.controller.composerEditRevision != 0)
        account.id: (
          account.controller.navigationIntent,
          account.controller.composerEditRevision,
        ),
  };

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (mobilePlatform &&
        !_exitPending &&
        (state == AppLifecycleState.inactive ||
            state == AppLifecycleState.hidden ||
            state == AppLifecycleState.paused)) {
      // Suspension can stop the debounce timers before they save the latest
      // draft. Start each writer now, including accounts that are offscreen.
      for (final account in _accounts.values) {
        if (!_signingOut.contains(account.id)) {
          unawaited(account.controller.flushLocalState());
        }
      }
      unawaited(_flushPreferences().catchError((Object _) {}));
    }
    if (state == AppLifecycleState.resumed) {
      _refreshMobilePush(request: true);
      // The device may have moved to another zone.
      _applySharedTimeZone();
      if (_unerased.isNotEmpty) _applyDeletedMessages();
    }
  }

  void _refreshMobilePush({bool request = false}) {
    for (final account in _pushAccounts.values) {
      unawaited(account.refresh(request: request));
    }
  }

  void _routeMobilePush() {
    final pending = _pendingPush;
    if (pending == null || !mounted || _exitPending || _addingAccount) return;
    final (:target, :intent, :interactions) = pending;
    bool current() =>
        _navigation.navigationIntent == intent &&
        mapEquals(interactions, _mobileInteractions);
    if (!current()) {
      _pendingPush = null;
      return;
    }
    final sequence = _pushTapSequence;
    final controller = _accounts[target.account]?.controller;
    final room = controller?.rooms.value
        .where((r) => r.id == target.room)
        .firstOrNull;
    if (controller == null || room == null) return;
    _pendingPush = null;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted ||
          _exitPending ||
          _signingOut.contains(target.account) ||
          sequence != _pushTapSequence ||
          _accounts[target.account]?.controller != controller ||
          !current()) {
        return;
      }
      _navigation.selectAccount(target.account, userInitiated: false);
      _navigator.currentState?.popUntil(
        (route) => route.settings.name != _mobileSettingsRoute,
      );
      setState(() {
        _revealedPush = (account: target.account, intent: intent);
        _mobileReveal++;
      });
      controller.notificationEvent.value = target.event;
      unawaited(
        controller
            .showNotificationMessage(room, target.event)
            .catchError((Object _) {}),
      );
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  final _conversationCache = ConversationCache();

  @override
  void didHaveMemoryPressure() => _conversationCache.clear();
  final _accounts = <String, ConnectedAccount>{};
  final _savedAccounts = <String, AccountRestoreRequest>{};
  final _accountErrors = <String, String>{};
  final _accountCleanups =
      <
        String,
        ({
          Future<void> Function() retry,
          Future<void> Function()? prepareLocalRemoval,
        })
      >{};
  final _openingAccounts = <String>{};
  final _notificationRouterAccountIds = <String>{};
  final _notificationStarts = <ConnectedAccount, Future<void>>{};
  Timer? _notificationRetry;
  final _signingOut = <String>{};
  final _navigation = AccountNavigation();
  late final NotificationRouter _notificationRouter;
  String? _activeId;
  ConnectedAccount? _activeOwner;
  ConnectedAccount? get _active => _accounts[_activeId];
  ChatController? get _controller => _active?.controller;
  NotificationCoordinator? get _notifications => _active?.notifications;
  bool _updatingAccounts = false, _userNavigated = false;
  int _restoreNavigationBaseline = 0;
  bool get _hasInteracted =>
      _userNavigated ||
      _navigation.navigationIntent > _restoreNavigationBaseline ||
      _accounts.values.any(
        (account) =>
            account.controller.navigationIntent > 0 ||
            account.controller.composerEditRevision > 0,
      );
  bool _notificationNavigation = false;
  String? _preferredRestoreAccount;
  ({String? account, bool grouped, bool recentRoomsFirst, ScopedSpace? space})?
  _lastNavigation;
  ({String? account, bool grouped, bool recentRoomsFirst, ScopedSpace? space})
  get _navigationState => (
    account: _navigation.activeAccountId,
    grouped: _navigation.grouped,
    recentRoomsFirst: _navigation.recentRoomsFirst,
    space: _navigation.preferredSpace,
  );
  bool _addingAccount = false;
  bool _betaNoticePresented = false;
  AppPreferences? _preferences;
  bool get _persistPreferences =>
      widget.preferencesStore != null ||
      widget.initialBackend == null &&
          widget.initialBackends.isEmpty &&
          widget.restoreSession == null &&
          widget.loadAccounts == null &&
          !const bool.fromEnvironment('BLOAT_PREVIEW');
  late final _preferenceStore =
      widget.preferencesStore ?? AppPreferencesStore();
  late final _preferenceWriter = PreferencesWriter(_preferenceStore);
  String? get _preferenceWarning => _preferenceWriter.warning;
  ChatController? _dropOwner;
  bool _restoring = true;
  String? _restoreError;
  Future<void> Function()? _logoutCleanup;
  bool _retryingLogoutCleanup = false;
  AppearancePreferences _appearance = const AppearancePreferences();
  os.DisplayPreferences? _displayPreferences;
  StreamSubscription<os.DesktopEvent>? _displayEvents, _unclaimedDrops;
  bool _nativeBackdrop = false;
  int _windowAppearanceGeneration = 0;
  final _settingsAppearance = ValueNotifier(const AppearancePreferences());
  final _settingsExperimental = ValueNotifier(const ExperimentalPreferences());
  final _settingsAppearanceUnavailable = ValueNotifier<String?>(null);
  final _auxiliaryWindowsBlocked = ValueNotifier(false);
  late final AppLifecycleListener _lifecycle;
  final _navigator = GlobalKey<NavigatorState>();
  final _settingsNavigator = GlobalKey<NavigatorState>();
  final _aboutNavigator = GlobalKey<NavigatorState>();
  final _settingsPanel = GlobalKey<SettingsPanelState>();
  SettingsSection _settingsSection = SettingsSection.appearance;
  String? _settingsAccountId;
  late final _routes = ConversationRouteObserver(_syncRouteVisibility);
  ChatController? _coveredController;
  VoidCallback? _revealRoute;
  Future<AppExitResponse>? _exiting;
  bool _exitPending = false;
  QuitIntent? _quitIntent;
  bool _reopening = false;
  bool _restartAfterQuit = false;
  bool _quitFailureVisible = false;
  Future<void> Function()? _quitCleanup;
  Future<void>? _restoration;
  final _pendingBackends = <({String? id, ChatBackend backend, bool select})>[];
  bool _exitApproved = false;
  bool _aboutOpen = false;
  VoidCallback? _revealAbout;
  final _aboutMenu = AboutMenu();
  final _settingsMenu = SettingsMenu();
  bool _settingsOpen = false;

  String? get _appearanceUnavailable {
    if (_restoreError != null) {
      return 'Appearance settings are unavailable until your saved preferences can be opened. Close Settings and retry in the main Bloat window.';
    }
    if (_restoring) {
      return 'Opening saved preferences… Appearance settings will be available when loading finishes.';
    }
    if (_persistPreferences &&
        _preferences == null &&
        _savedAccounts.isNotEmpty) {
      return 'Appearance settings will be available after a saved account opens. Check the account in the main Bloat window.';
    }
    return null;
  }

  void _syncSettingsAvailability() {
    _settingsAppearanceUnavailable.value = _appearanceUnavailable;
  }

  void _maybeShowBetaNotice() {
    // With a legacy workspace, wait for the first restored account to
    // migrate its settings before offering to save a new preference.
    if (!widget.showBetaNotice ||
        _betaNoticePresented ||
        _appearanceUnavailable != null ||
        _preferences?.hideBetaNotice == true) {
      return;
    }
    _betaNoticePresented = true;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      final context = _navigator.currentContext;
      if (!mounted || context == null || _exitPending) return;
      final hide = await showBloatDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (_) => const BetaNoticeDialog(),
      );
      if (hide != true || !mounted || _exitPending) return;
      final next = (_preferences ?? const AppPreferences()).copyWith(
        hideBetaNotice: true,
      );
      _preferences = next;
      if (_persistPreferences) _preferenceWriter.schedule(next);
    });
  }

  bool _requestSettings({
    SettingsSection? section,
    String? accountId,
    ValueChanged<MobileDestination>? onMobileDestination,
  }) {
    final context = _navigator.currentContext;
    // Never replace preferences that are still loading or could not be read.
    if (!mounted ||
        _exitPending ||
        _restartAfterQuit ||
        _appearanceUnavailable != null ||
        context == null) {
      return false;
    }
    if (widget.windows case final windows?) {
      final panel = _settingsPanel.currentState;
      if (section != null) {
        final targetAccount = section == SettingsSection.accounts
            ? accountId ?? _activeId
            : accountId;
        if (panel?.requestSection(section, targetAccount) ?? true) {
          // Retain accepted requests before the first frame and through a
          // queued close/reopen. Busy or child-route refusals are not deferred.
          setState(() {
            _settingsSection = section;
            _settingsAccountId =
                targetAccount ??
                panel?.selectedAccountId ??
                _settingsAccountId ??
                _activeId;
          });
        }
      } else if (panel != null) {
        _settingsSection = panel.selectedSection;
        _settingsAccountId = panel.selectedAccountId;
      }
      unawaited(
        _showAuxiliaryWindow(windows, windows.showSettings, 'Settings'),
      );
      return true;
    }
    if (_settingsOpen) return true;
    _settingsOpen = true;
    unawaited(
      _showSettings(
        context,
        section,
        accountId ?? _activeId,
        onMobileDestination,
      ),
    );
    return true;
  }

  Future<void> _showAuxiliaryWindow(
    AppWindows windows,
    Future<void> Function() show,
    String name,
  ) async {
    try {
      await show();
    } catch (_) {
      if (!mounted || _exitPending) return;
      // The native host itself may be unavailable; don't turn an open failure
      // into an unhandled error while trying to present its notice.
      await windows.showMain().catchError((Object _) {});
      final context = _navigator.currentContext;
      if (context != null && context.mounted) {
        showBloatNotice(context, 'Could not open the $name window. Try again.');
      }
    }
  }

  Future<void> _closeSettingsWindow() async {
    if (!mounted || _exitPending) return;
    final navigator = _settingsNavigator.currentState;
    // Native close/Cmd+W first dismisses an account's child dialog, respecting
    // its PopScope. It must not discard an in-flight security operation.
    if (navigator?.canPop() == true) {
      await navigator!.maybePop();
      return;
    }
    final panel = _settingsPanel.currentState;
    if (panel?.canDismiss != true) return;
    _settingsSection = panel!.selectedSection;
    _settingsAccountId = panel.selectedAccountId;
    try {
      await widget.windows?.closeSettings();
    } catch (_) {
      if (!mounted ||
          _exitPending ||
          !panel.mounted ||
          widget.windows?.settingsOpen != true) {
        return;
      }
      showBloatNotice(
        panel.context,
        'Could not close the Settings window. Try again.',
      );
    }
  }

  void _windowsChanged() {
    if (mounted) setState(() {});
  }

  Future<void> _showSettings(
    BuildContext context,
    SettingsSection? section,
    String? accountId,
    ValueChanged<MobileDestination>? onMobileDestination,
  ) async {
    try {
      final mobile = mobilePlatform;
      final panel = ValueListenableBuilder<bool>(
        valueListenable: _auxiliaryWindowsBlocked,
        builder: (_, blocked, child) => ExcludeFocus(
          excluding: blocked,
          child: AbsorbPointer(absorbing: blocked, child: child),
        ),
        child: SettingsPanel(
          standalone: mobile,
          experimental: _settingsExperimental,
          onExperimentalChanged: _setExperimental,
          appearance: _settingsAppearance,
          appearanceUnavailable: _settingsAppearanceUnavailable,
          onAppearanceChanged: _setAppearance,
          navigation: _navigation,
          notificationsForAccount: (id) =>
              mobile ? null : _accounts[id]?.notifications,
          mobilePushForAccount: (id) => _pushAccounts[id],
          initialSection: section ?? SettingsSection.appearance,
          openMobileSection: section != null,
          initialAccountId: accountId,
        ),
      );
      if (mobile) {
        final destination = await Navigator.of(context, rootNavigator: true)
            .push<MobileDestination>(
              CupertinoPageRoute<MobileDestination>(
                settings: const RouteSettings(name: _mobileSettingsRoute),
                builder: (_) => panel,
              ),
            );
        if (mounted && destination != null) {
          onMobileDestination?.call(destination);
        }
      } else {
        await showBloatDialog<void>(
          context: context,
          barrierDismissible: false,
          builder: (_) => panel,
        );
      }
    } catch (_) {
      if (mounted && context.mounted && !_exitPending) {
        showBloatNotice(context, 'Could not open settings. Try again.');
      }
    } finally {
      _settingsOpen = false;
    }
  }

  void _setExitPending(bool value) {
    _exitPending = value;
    _auxiliaryWindowsBlocked.value = value;
  }

  bool _requestAbout() {
    if (!mounted || _exitPending || _restartAfterQuit) return false;
    final windows = widget.windows;
    if (windows != null) {
      unawaited(_showAuxiliaryWindow(windows, windows.showAbout, 'About'));
      return true;
    }
    final context = _navigator.currentContext;
    if (context == null) return false;
    if (_aboutOpen) return true;
    _aboutOpen = true;
    _revealAbout = _controller?.obscureConversation();
    unawaited(
      showLicensesPanel(context).whenComplete(() {
        _aboutOpen = false;
        _revealAbout?.call();
        _revealAbout = null;
      }),
    );
    return true;
  }

  Future<void> _closeAboutWindow() async {
    if (!mounted || _exitPending) return;
    try {
      await widget.windows?.closeAbout();
    } catch (_) {
      if (!mounted || _exitPending || widget.windows?.aboutOpen != true) return;
      final context = _aboutNavigator.currentContext;
      if (context != null && context.mounted) {
        showBloatNotice(
          context,
          'Could not close the About window. Try again.',
        );
      }
    }
  }

  Future<AppExitResponse> _requestExit() {
    if (_exiting != null) return _exiting!;
    if (_restartAfterQuit) {
      // A fresh user quit must still end the process while the old owner is
      // closing. System requests retain the checked restoration transition.
      return _exitDuringRestoration();
    }
    // Room navigation and composer edits may not change the account-list
    // snapshot. Capture that explicit choice before quit blocks new writes.
    if (_accounts.isNotEmpty && !_restoring && _restoreError == null) {
      _queuePreferences();
    }
    _quitIntent = QuitIntent();
    setState(() => _setExitPending(true));
    var committed = false;
    return _exiting = _exit()
        .then((response) {
          committed = response == AppExitResponse.exit;
          _exitApproved = committed;
          if (committed) _closePendingBackend();
          return response;
        })
        .whenComplete(() {
          _exiting = null;
          _quitIntent = null;
          // Successful exit has disposed the controller. Keep its subtree
          // blocked until the engine closes instead of rebuilding that owner.
          if (mounted && !committed && !_restartAfterQuit) {
            setState(() {
              _setExitPending(false);
              _reopening = false;
              _attachPendingBackend();
            });
            // Native cancellation may wake an action before finish() replies.
            // Activation declined while _exitPending was true; retry only
            // after this same quit has released the application's owner fence.
            _notificationRouter.resumePendingOpens();
            for (final account in _accounts.values) {
              unawaited(_resumeNotificationStartup(account));
            }
          }
        });
  }

  Future<AppExitResponse> _exitDuringRestoration() async {
    if (await widget.quitPresentation.isUserInitiated()) {
      _exitApproved = true;
      _closePendingBackend();
      return AppExitResponse.exit;
    }
    await widget.quitPresentation.finish();
    return AppExitResponse.cancel;
  }

  Future<AppExitResponse> _exit() async {
    final intent = _quitIntent!;
    final userInitiated = await widget.quitPresentation.isUserInitiated();
    final quit = QuitCoordinator(
      waitForSends: !userInitiated,
      controller: _controller,
      reads: _active?.reads,
      notifications: _notifications,
      additionalAccounts: [
        for (final account in _accounts.values)
          if (account != _active)
            QuitAccount(
              controller: account.controller,
              reads: account.reads,
              notifications: account.notifications,
            ),
      ],
      desktop: widget.desktopServices,
      onCommitted: _unbindAttachmentDrops,
      onSaveFailure: (failure) async {
        if (intent.reopenRequested) return QuitDecision.keepOpen;
        // Explicit quit has a short native deadline. Do not reopen the app or
        // wait for a dialog when its best-effort local save fails.
        if (userInitiated) return QuitDecision.discard;
        return _quitFailure(failure);
      },
      onPreparing: () async {
        await widget.quitPresentation.begin();
        await _notificationRouter.pauseForQuit();
      },
      saveAppState: _flushPreferences,
      intent: intent,
      // A reopen arriving during commit may restore in this process. The OS
      // plugin's dispose is permanent; AppKit tears it down on actual exit.
      disposeDesktop: false,
    );
    final committed = await quit.run();
    if (committed && !intent.reopenRequested) return AppExitResponse.exit;
    if (!committed) {
      await _notificationRouter.resumeAfterQuit();
      _notificationRouter.resumePendingOpens();
    }
    await widget.quitPresentation.finish();
    if (committed) {
      // Commit cannot be undone. Close the old account before a cold restore.
      _quitCleanup = quit.finishCleanup;
      _restartAfterQuit = true;
      // Let Flutter finish notifying its snapshot of lifecycle observers before
      // unmounting the old input widgets and their observers.
      Timer.run(() => unawaited(_restoreAfterQuit()));
    }
    return AppExitResponse.cancel;
  }

  Future<void> _restoreAfterQuit() async {
    if (!mounted) return;
    setState(() {
      _updatingAccounts = true;
      _navigation.updateAccounts(const []);
      _updatingAccounts = false;
      _accounts.clear();
      _savedAccounts.clear();
      _activeId = null;
      _activeOwner = null;
      // This is a new restored UI. Earlier navigation chose its saved account;
      // only navigation after this boundary may override that selection.
      _userNavigated = false;
      _restoreNavigationBaseline = _navigation.navigationIntent;
    });
    // An acquisition already in flight still owns its result. Let it publish
    // into the pending set, then reload the catalog without opening that store
    // a second time during a committed-quit reopen.
    await _restoration;
    await _restore();
    if (!mounted || _exitApproved) return;
    setState(() {
      _restartAfterQuit = false;
      _setExitPending(false);
      _reopening = false;
      if (_restoreError == null) _attachPendingBackend();
    });
  }

  void _reopenDuringQuit() {
    final intent = _quitIntent;
    if (intent == null) return;
    intent.reopenRequested = true;
    if (mounted && !_quitFailureVisible) setState(() => _reopening = true);
  }

  Future<QuitDecision> _quitFailure(Object failure) async {
    await widget.quitPresentation.restore();
    if (mounted) setState(() => _reopening = false);
    final context = _navigator.currentContext;
    if (context == null || !context.mounted) return QuitDecision.keepOpen;
    _quitFailureVisible = true;
    try {
      final decision =
          await showBloatDialog<QuitDecision>(
            context: context,
            barrierDismissible: false,
            builder: (context) => BloatDialog(
              title: const Text('Changes could not be saved'),
              content: Text(
                failure is ChatFailure ? failure.message : 'Your latest changes have not been saved. Retry or keep Bloat open.',
              ),
              actions: [
                BloatTextButton(
                  onPressed: () =>
                      Navigator.pop(context, QuitDecision.keepOpen),
                  child: const Text('Keep open'),
                ),
                BloatTextButton(
                  onPressed: () => Navigator.pop(context, QuitDecision.discard),
                  child: const Text('Discard unsaved changes and quit'),
                ),
                BloatButton(
                  onPressed: () => Navigator.pop(context, QuitDecision.retry),
                  child: const Text('Retry saving'),
                ),
              ],
            ),
          ) ??
          QuitDecision.keepOpen;
      if (decision != QuitDecision.keepOpen) {
        _quitIntent?.reopenRequested = false;
      }
      return decision;
    } finally {
      _quitFailureVisible = false;
    }
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _navigation.retryArchives = _refreshArchives;
    unawaited(_refreshArchives());
    _preferenceWriter.addListener(_preferencesChanged);
    widget.windows?.addListener(_windowsChanged);
    widget.windows?.onCloseSettings = _closeSettingsWindow;
    widget.windows?.onCloseAbout = _closeAboutWindow;
    _watchDisplayPreferences();
    _syncWindowAppearance();
    _unclaimedDrops = widget.desktopServices.events.listen(
      _closeUnclaimedDrop,
      onError: (Object _) {},
    );
    _lifecycle = AppLifecycleListener(
      onExitRequested: _requestExit,
      onResume: () {
        if (_exitPending) return;
        for (final account in _accounts.values) {
          if (!_signingOut.contains(account.id)) {
            account.controller.retryRoomSync(onResume: true);
          }
        }
      },
    );
    widget.quitPresentation.attach(_reopenDuringQuit);
    _aboutMenu.attach(_requestAbout);
    _settingsMenu.attach(_requestSettings);
    _notificationRouter = NotificationRouter(
      desktop: widget.desktopServices,
      openVerificationRequests: (id) =>
          _requestSettings(section: SettingsSection.accounts, accountId: id),
      activateAccount: (id) async {
        if (_exitPending || !_accounts.containsKey(id)) return false;
        _notificationNavigation = true;
        try {
          _navigation.selectAccount(id, userInitiated: false);
        } finally {
          _notificationNavigation = false;
        }
        return true;
      },
      savePreferences: (id, preferences) async {
        if (_persistPreferences) {
          await AccountRegistry().writeNotificationPreferences(id, preferences);
        }
      },
    );
    _navigation.addListener(_navigationChanged);
    if (MobilePushTransport.current case final transport?) {
      _navigation.addListener(_routeMobilePush);
      final service = _mobilePush = MobilePushService(transport: transport);
      unawaited(
        service
            .start(_refreshMobilePush, (target) {
              if (!mounted) return;
              _pushTapSequence++;
              _pendingPush = (
                target: target,
                intent: _navigation.navigationIntent,
                interactions: _mobileInteractions,
              );
              _routeMobilePush();
            })
            .catchError((Object _) {}),
      );
    }
    if (widget.initialBackend != null) {
      _attach(widget.initialBackend!);
    } else if (widget.initialBackends.isNotEmpty) {
      for (final backend in widget.initialBackends) {
        _attach(backend, select: _accounts.isEmpty);
      }
    } else if (const bool.fromEnvironment('BLOAT_PREVIEW')) {
      _attach(ThreadedPreviewBackend());
    } else {
      unawaited(_restore());
    }
  }

  void _attach(ChatBackend backend, {String? id, bool select = true}) {
    if (_exitPending) {
      // A login/restore may complete after quit captured its account owner.
      // Retain it for cancellation, or close it if exit was already approved.
      if (_exitApproved) {
        unawaited(backend.shutdown().catchError((Object _) {}));
      } else {
        _pendingBackends.add((id: id, backend: backend, select: select));
      }
      return;
    }
    id ??= backend is NotificationBackend
        ? (backend as NotificationBackend).notificationAccountId
        : backend.userId;
    if (_accounts.containsKey(id)) {
      if (!identical(_accounts[id]!.controller.backend, backend)) {
        unawaited(backend.shutdown().catchError((Object _) {}));
      }
      return;
    }
    final controller = ChatController(backend, cache: _conversationCache);
    final account = ConnectedAccount(id, controller, widget.desktopServices);
    _accounts[id] = account;
    if (backend is NotificationBackend && !mobilePlatform) {
      _notificationRouterAccountIds.add(id);
    }
    _openingAccounts.remove(id);
    _accountErrors.remove(id);
    final migratingPreferences = _preferences == null;
    _preferences ??= AppPreferences.fromWorkspace(controller.workspace);
    _appearance = _preferences!.appearance;
    _conversationCache.maxBytes = _appearance.conversationCacheLimit.bytes;
    _settingsAppearance.value = _appearance;
    _settingsExperimental.value = _preferences!.experimental;
    controller.threadNames.setEnabled(_preferences!.experimental.threadNames);
    _syncViews(select: select || _activeId == null ? id : null);
    if (migratingPreferences && controller.workspace.selectedSpaceId != null) {
      _updatingAccounts = true;
      _navigation.selectSpace((
        accountId: id,
        spaceId: controller.workspace.selectedSpaceId!,
      ), userInitiated: false);
      _lastNavigation = _navigationState;
      _updatingAccounts = false;
    }
    if (_mobilePush case final service? when backend is MobilePushBackend) {
      final push = MobilePushAccount(
        id,
        backend as MobilePushBackend,
        service,
        reads: controller.reads,
        rooms: controller.rooms,
      );
      _pushAccounts[id] = push;
      unawaited(push.refresh(request: true));
    }
    unawaited(_startNotifications(account));
    unawaited(account.reads.start());
    controller.start();
    _restoring = false;
    _restoreError = null;
    _syncSettingsAvailability();
    _queuePreferences();
    _maybeShowBetaNotice();
  }

  void _attachPendingBackend() {
    final pending = _pendingBackends.toList();
    _pendingBackends.clear();
    for (final entry in pending) {
      _attach(entry.backend, id: entry.id, select: entry.select);
    }
  }

  void _closePendingBackend() {
    final pending = _pendingBackends.toList();
    _pendingBackends.clear();
    for (final entry in pending) {
      unawaited(entry.backend.shutdown().catchError((Object _) {}));
    }
  }

  Future<void> _startNotifications(ConnectedAccount account) {
    if (mobilePlatform) return Future.value();
    if (account.notifications != null) return Future.value();
    // Cancellation can retry a startup that yielded while quit owned the app.
    // Reuse any surviving attempt so only one coordinator attaches per owner.
    return _notificationStarts[account] ??= _startNotificationsOnce(account)
        .whenComplete(() {
          _notificationStarts.remove(account);
        });
  }

  Future<void> _resumeNotificationStartup(ConnectedAccount account) async {
    // A pre-quit attempt may still be returning from its exit-pending guard.
    // Wait for its ownership to settle before deciding whether to retry it.
    await _notificationStarts[account];
    if (!mounted || _exitPending || _accounts[account.id] != account) return;
    await _startNotifications(account);
  }

  Future<void> _startNotificationsOnce(ConnectedAccount account) async {
    if (account.controller.backend is! NotificationBackend) return;
    try {
      await _notificationRouter.registerAccounts(
        {
          ..._savedAccounts.keys,
          ..._accounts.keys,
        }.difference(_accountCleanups.keys.toSet()),
      );
      final legacy = (await widget.desktopServices.status()).preferences;
      final preferences = _persistPreferences
          ? await AccountRegistry().readNotificationPreferences(
              account.id,
              legacyPreferences: legacy,
            )
          : legacy;
      if (!mounted || _exitPending || _accounts[account.id] != account) return;
      final notifications = await _notificationRouter.attach(
        account.id,
        account.controller,
        preferences: preferences,
      );
      if (!mounted || _accounts[account.id] != account) {
        if (identical(
          _notificationRouter.forAccount(account.id),
          notifications,
        )) {
          await _notificationRouter.remove(account.id);
        }
        return;
      }
      setState(() {
        account.notifications = notifications;
        // An already-open Settings route listens to the account projection.
        _syncViews();
      });
      _notificationRouter.setActive(_activeId, userInitiated: false);
    } catch (_) {
      // Account registration and preferences can fail before a coordinator
      // exists. Keep chat available and retry those stages as well as native
      // coordinator initialization. Quit never waits for this timer.
      if (mounted && !_exitPending && _accounts[account.id] == account) {
        _notificationRetry ??= Timer(const Duration(seconds: 5), () {
          _notificationRetry = null;
          if (!mounted || _exitPending) return;
          for (final account in _accounts.values) {
            if (account.notifications == null) {
              unawaited(_startNotifications(account));
            }
          }
        });
      }
    }
  }

  /// Keeps as many rooms' live history loaded as the memory setting allows,
  /// shared by the signed-in accounts.
  void _applyWarmRooms() {
    final rooms = _appearance.conversationCacheLimit.warmRoomsPerAccount(
      _accounts.length,
    );
    for (final account in _accounts.values) {
      if (account.controller.backend case final WarmRoomsBackend backend) {
        // A closing account cannot keep rooms loaded anyway.
        unawaited(backend.setWarmRooms(rooms).catchError((Object _) {}));
      }
    }
    _applyDeletedMessages();
    _applySharedTimeZone();
  }

  late final _timeZoneSharing = TimeZoneSharing(
    onSharesChanged: (shares) {
      if (!mounted || _preferences == null) return;
      _preferences = _preferences!.copyWith(timeZoneShares: shares);
      _queuePreferences();
    },
    onRetry: () {
      if (mounted) _applySharedTimeZone();
    },
  )..pendingRemovals.addListener(_publishTimeZoneRemovals);

  void _publishTimeZoneRemovals() =>
      timeZoneRemovals.value = _timeZoneSharing.pendingRemovals.value.length;

  TimeZoneAccount? _timeZoneAccount(String id) =>
      switch (_accounts[id]?.controller.backend) {
        final ProfileTimeZoneBackend backend? => (
          userId: _accounts[id]!.controller.backend.userId,
          backend: backend,
        ),
        _ => null,
      };

  /// Brings each open account's profile zone to Share my time zone: this
  /// device's zone while it is on, and none from this app once it is off.
  /// Run when the setting changes, an account opens and the app returns.
  void _applySharedTimeZone() {
    final rules = timeZoneRules;
    if (!rules.supported) return;
    if (!_appearance.shareTimeZone) profileTimeZones.clear();
    unawaited(
      _timeZoneSharing.sync(
        share: _appearance.shareTimeZone,
        zone: () async {
          try {
            return await rules.current();
          } on Object {
            return null;
          }
        },
        accounts: {for (final id in _accounts.keys) id: ?_timeZoneAccount(id)},
      ),
    );
  }

  /// Keeps what removed messages said in every account while Show deleted
  /// messages is on; turning it off erases what was kept. Applied with the
  /// warm rooms, before an account's first sync.
  ///
  /// An erase that fails is reported in Settings and tried again when the
  /// app returns and every five minutes until it works or the setting is
  /// turned back on.
  void _applyDeletedMessages() {
    final keep = _appearance.showDeletedMessages;
    if (keep) _publishUnerased(clear: true);
    for (final MapEntry(key: id, value: account) in _accounts.entries) {
      if (account.controller.backend
          case final DeletedMessagesBackend backend) {
        unawaited(
          backend
              .setKeepDeletedMessages(keep)
              .then(
                (_) {
                  if (_unerased.remove(id)) _publishUnerased();
                },
                onError: (Object _) {
                  if (keep || !mounted || _appearance.showDeletedMessages) {
                    return;
                  }
                  _unerased.add(id);
                  _publishUnerased();
                  _eraseRetry ??= Timer(const Duration(minutes: 5), () {
                    _eraseRetry = null;
                    if (mounted) _applyDeletedMessages();
                  });
                },
              ),
        );
      }
    }
  }

  /// Accounts whose kept deleted messages could not be erased yet.
  final _unerased = <String>{};
  Timer? _eraseRetry;

  void _publishUnerased({bool clear = false}) {
    if (clear) _unerased.clear();
    _unerased.removeWhere((id) => !_accounts.containsKey(id));
    if (_unerased.isEmpty) {
      _eraseRetry?.cancel();
      _eraseRetry = null;
    }
    unerasedDeletedMessages.value = _unerased.length;
  }

  void _syncViews({String? select}) {
    _updatingAccounts = true;
    final ids = {..._savedAccounts.keys, ..._accounts.keys};
    _navigation.updateAccounts([
      for (final id in ids)
        AccountView(
          id: id,
          userId:
              _accounts[id]?.controller.backend.userId ??
              _savedAccounts[id]!.userId,
          controller: _accounts[id]?.controller,
          restoring: _openingAccounts.contains(id),
          removing: _signingOut.contains(id),
          error: _accountErrors[id],
        ),
    ]);
    if (select != null) {
      _navigation.selectAccount(select, userInitiated: false);
    }
    if (_navigation.active?.controller == null && _accounts.isNotEmpty) {
      _navigation.selectAccount(_accounts.keys.first, userInitiated: false);
    }
    _lastNavigation = _navigationState;
    _updatingAccounts = false;
    _activate(_navigation.activeAccountId);
    _applyWarmRooms();
    if (_notificationRouterAccountIds.isNotEmpty && !_exitPending) {
      unawaited(
        _notificationRouter
            .registerAccounts(
              {
                ..._savedAccounts.keys,
                ..._accounts.keys,
              }.difference(_accountCleanups.keys.toSet()),
            )
            .catchError((Object _) {}),
      );
    }
    _syncSettingsAvailability();
  }

  void _activate(String? id, {bool userInitiated = false}) {
    final owner = _accounts[id];
    // The catalog can select this ID before its live owner has restored.
    if (id == _activeId && identical(owner, _activeOwner)) return;
    _activeOwner?.hide();
    _activeId = id;
    _activeOwner = owner;
    _syncRouteVisibility();
    _active?.show();
    _revealAbout?.call();
    _revealAbout = _aboutOpen ? _controller?.obscureConversation() : null;
    if (_controller case final controller?) {
      _bindAttachmentDrops(controller);
    } else {
      _unbindAttachmentDrops();
    }
    _notificationRouter.setActive(id, userInitiated: userInitiated);
    _syncWindowAppearance();
  }

  void _syncRouteVisibility() {
    if (!mounted) return;
    final owner = _routes.covered ? _controller : null;
    if (identical(owner, _coveredController)) return;
    _revealRoute?.call();
    _coveredController = owner;
    _revealRoute = owner?.obscureConversation();
  }

  void _navigationChanged() {
    if (_updatingAccounts || !mounted || _exitPending) return;
    final next = _navigationState;
    if (next == _lastNavigation) return;
    final previous = _lastNavigation;
    _lastNavigation = next;
    if (_navigation.activeAccountId != _activeId) {
      if (!_notificationNavigation) _userNavigated = true;
      setState(
        () => _activate(
          _navigation.activeAccountId,
          userInitiated: !_notificationNavigation,
        ),
      );
    } else if (previous?.space != next.space && !_notificationNavigation) {
      _notificationRouter.setActive(_activeId);
    }
    _queuePreferences();
  }

  Future<void> _finishQuitCleanup() async {
    if (_quitCleanup == null) return;
    await _quitCleanup!();
    for (final id in _notificationRouterAccountIds.toList()) {
      await _notificationRouter.remove(id);
      _notificationRouterAccountIds.remove(id);
    }
    _quitCleanup = null;
    try {
      await _notificationRouter.resumeAfterQuit();
    } catch (_) {
      // Notification status reports its own platform failures after restore.
    }
  }

  Future<void> _restore() =>
      _restoration ??= _restoreOnce().whenComplete(() => _restoration = null);

  Future<void> _restoreOnce() async {
    setState(() {
      _restoring = true;
      _restoreError = null;
      _syncSettingsAvailability();
    });
    try {
      await _finishQuitCleanup();
      if (_exitApproved) return;
      if (widget.restoreSession != null) {
        final backend = _pendingBackends.isEmpty
            ? await widget.restoreSession!()
            : null;
        if (!mounted) {
          await backend?.shutdown();
          return;
        }
        setState(() {
          if (backend != null) _attach(backend);
          _attachPendingBackend();
          _restoring = false;
        });
        return;
      }
      if (_persistPreferences) {
        _preferences = await _preferenceStore.read();
        _preferredRestoreAccount = _preferences?.selectedAccountId;
        if (_preferences case final preferences?) {
          _timeZoneSharing.restore(preferences.timeZoneShares);
          _appearance = preferences.appearance;
          _conversationCache.maxBytes =
              _appearance.conversationCacheLimit.bytes;
          _settingsAppearance.value = _appearance;
          _settingsExperimental.value = preferences.experimental;
          _updatingAccounts = true;
          _navigation.setGrouped(preferences.grouped);
          _navigation.setRecentRoomsFirst(preferences.recentRoomsFirst);
          _updatingAccounts = false;
          _syncWindowAppearance();
        }
      }
      final requests = await _savedSignIns();
      if (!mounted || _exitApproved) return;
      for (final request in requests) {
        _savedAccounts[request.id] = request;
      }
      // An account signed out elsewhere can no longer have its zone removed
      // from here.
      _timeZoneSharing.retain({..._savedAccounts.keys, ..._accounts.keys});
      setState(() {
        _restoring = false;
        _syncViews();
      });
      _maybeShowBetaNotice();
      final preferences = _preferences;
      if (preferences?.selectedSpaceAccountId != null &&
          preferences?.selectedSpaceId != null) {
        _updatingAccounts = true;
        _navigation.selectSpace((
          accountId: preferences!.selectedSpaceAccountId!,
          spaceId: preferences.selectedSpaceId!,
        ), userInitiated: false);
        _lastNavigation = _navigationState;
        _updatingAccounts = false;
      }
      final pendingIds = {
        for (final pending in _pendingBackends)
          pending.id ??
              (pending.backend is NotificationBackend
                  ? (pending.backend as NotificationBackend)
                        .notificationAccountId
                  : pending.backend.userId),
      };
      await Future.wait(
        requests
            .where((request) => !pendingIds.contains(request.id))
            .map(_restoreAccount),
      );
      if (mounted) {
        setState(() {
          _restoring = false;
          // A committed reopen may have retained acquisitions while cleanup
          // failed. A later successful retry must publish those exact owners.
          if (!_exitPending) _attachPendingBackend();
        });
      }
    } catch (error) {
      if (mounted) {
        setState(() {
          _restoring = false;
          _restoreError = error is ChatFailure ? error.message : 'Could not open your saved account. Your local data has been preserved.';
          if (error is LogoutCleanupFailure) {
            _logoutCleanup = error.retryCleanup;
          }
        });
      }
    } finally {
      if (mounted) _syncSettingsAvailability();
    }
  }

  Future<List<AccountRestoreRequest>> _savedSignIns() async =>
      widget.loadAccounts != null
      ? await widget.loadAccounts!()
      : [
          for (final info in await AccountRegistry().list())
            AccountRestoreRequest(
              id: info.storeId,
              userId: info.userId,
              restore: () => NativeBackend.restore(
                vault: SessionVault.forAccount(info.storeId),
              ),
              removeSavedSignIn: () => NativeBackend.removeSavedSignIn(
                vault: SessionVault.forAccount(info.storeId),
              ),
            ),
        ];

  /// A sign-in can save its account and still fail on a later secure-storage
  /// write. Signing in again is then refused as a duplicate of an account
  /// the user cannot see. Open each saved account that this process has not
  /// shown yet, as a restore would.
  void _signInFailed(Object error) {
    if (_exitPending ||
        error is! ChatFailure ||
        error.kind != ChatFailureKind.storage &&
            error is! DuplicateAccountFailure ||
        // Injected accounts and previews have no saved catalog.
        widget.initialBackend != null ||
        widget.initialBackends.isNotEmpty ||
        widget.restoreSession != null ||
        const bool.fromEnvironment('BLOAT_PREVIEW')) {
      return;
    }
    unawaited(() async {
      try {
        final requests = await _savedSignIns();
        if (!mounted || _exitPending) return;
        final added = [
          for (final request in requests)
            if (!_savedAccounts.containsKey(request.id) &&
                !_accounts.containsKey(request.id))
              request,
        ];
        for (final request in added) {
          _savedAccounts[request.id] = request;
        }
        await Future.wait(added.map(_restoreAccount));
      } catch (_) {
        // The sign-in shows its own error, and the next launch restores
        // any saved account.
      }
    }());
  }

  /// A sign-out that completes while its account restores never attached
  /// notifications in this process. Publishing the remaining accounts lets the
  /// platform forget the signed-out account's delivery records even when no
  /// other account starts notifications, without touching other accounts'.
  void _forgetNotificationScope(String id) {
    if (_exitPending) return;
    unawaited(
      _notificationRouter
          .registerAccounts(
            {
              ..._savedAccounts.keys,
              ..._accounts.keys,
            }.difference(_accountCleanups.keys.toSet()).difference({id}),
          )
          .catchError((Object _) {}),
    );
  }

  Future<void> _restoreAccount(AccountRestoreRequest request) async {
    if (_openingAccounts.contains(request.id) ||
        _signingOut.contains(request.id) ||
        _accounts.containsKey(request.id)) {
      return;
    }
    _openingAccounts.add(request.id);
    _accountErrors.remove(request.id);
    if (mounted) setState(_syncViews);
    try {
      final cleanup = _accountCleanups[request.id];
      if (cleanup != null) {
        await cleanup.retry();
        _accountCleanups.remove(request.id);
        await _refreshArchives();
        _savedAccounts.remove(request.id);
        _forgetNotificationScope(request.id);
        return;
      }
      final backend = await request.restore();
      if (!mounted) {
        await backend?.shutdown();
        return;
      }
      if (backend != null) {
        setState(
          () => _attach(
            backend,
            id: request.id,
            select:
                !_hasInteracted &&
                !_routes.covered &&
                _preferredRestoreAccount == request.id,
          ),
        );
      } else {
        await _refreshArchives();
        _savedAccounts.remove(request.id);
        _forgetNotificationScope(request.id);
        // Restore finished an interrupted removal or sign-out, whose own
        // path never reached its mobile cleanup. Finish it as _removeAccount
        // does: local removal cannot withdraw the account's pusher.
        await _mobilePush?.clear(request.id).catchError((Object _) {});
        if (_savedAccounts.isEmpty && _accounts.isEmpty) {
          await _mobilePush?.unregister().catchError((Object _) {});
        }
      }
    } catch (error) {
      if (error is LogoutCleanupFailure && error.retryCleanup != null) {
        _accountCleanups[request.id] = (
          retry: error.retryCleanup!,
          prepareLocalRemoval: error.prepareLocalRemoval,
        );
      }
      _accountErrors[request.id] = error is ChatFailure
          ? error.message
          : 'Could not open this account. Its local data has been preserved.';
    } finally {
      _openingAccounts.remove(request.id);
      if (mounted && !_exitApproved) {
        setState(_syncViews);
        if (request.id == _preferredRestoreAccount &&
            _accounts.isNotEmpty &&
            !_restoring &&
            _restoreError == null) {
          _queuePreferences();
        }
      }
    }
  }

  int _archiveGeneration = 0;
  bool get _hasArchiveSearch =>
      _navigation.archives.isNotEmpty || _navigation.archiveError != null;
  Future<void> _refreshArchives() async {
    final load = widget.loadArchives;
    if (load == null &&
        (widget.initialBackend != null ||
            widget.initialBackends.isNotEmpty ||
            widget.restoreSession != null ||
            widget.loadAccounts != null ||
            const bool.fromEnvironment('BLOAT_PREVIEW'))) {
      return;
    }
    final generation = ++_archiveGeneration;
    try {
      final catalog = load == null
          ? await loadHistoryArchives()
          : (entries: await load(), unreadable: 0, damaged: <String>{});
      final entries = catalog.entries;
      if (!mounted || generation != _archiveGeneration) {
        for (final entry in entries) {
          if (!identical(_navigation.archives[entry.storeId], entry)) {
            entry.dispose();
          }
        }
        return;
      }
      _navigation.discardDamagedArchives = catalog.damaged.isEmpty
          ? null
          : () async {
              await const AccountRegistry().discardDamagedBackups(
                catalog.damaged,
              );
              await _refreshArchives();
            };
      setState(
        () => _navigation.updateArchives(
          entries,
          error: catalog.damaged.isNotEmpty
              ? 'Some removed sign-ins have unreadable credential backups. Their encrypted history is still on this device.'
              : catalog.unreadable == 0
              ? null
              : 'Some older archives could not be read. Check secure storage and retry.',
        ),
      );
    } catch (_) {
      if (mounted && generation == _archiveGeneration) {
        _navigation.discardDamagedArchives = null;
        setState(
          () => _navigation.updateArchives(
            null,
            error: 'Could not read the archive catalog. Unlock secure storage and retry.',
          ),
        );
      }
    }
  }

  void _openArchives() {
    final context = _navigator.currentContext;
    if (context != null) {
      showArchivedSearch(context, _navigation);
    }
  }

  Future<void> _logout() async {
    if (_activeId case final id?) await _logoutAccount(id);
  }

  Future<void> _logoutAccount(String id) async {
    final account = _accounts[id];
    if (account == null || !_signingOut.add(id)) return;
    // Publish the removal before revocation, so Settings and the shells show
    // the account as being cleaned up while the server is slow.
    if (mounted) setState(_syncViews);
    try {
      final controller = account.controller;
      // This device's zone comes off the profile it put it on; the session
      // that could remove it later is ending.
      if (_timeZoneAccount(id) case final zoneAccount?) {
        await _timeZoneSharing.release(id, zoneAccount);
      }
      if (controller.backend is SignOutIntentBackend) {
        await controller.finishBeforeShutdown(
          (controller.backend as SignOutIntentBackend).markSignOutIntent,
        );
      }
      try {
        await controller.flushLocalStateChecked();
        if (controller.backend is SessionPersistenceBackend) {
          await (controller.backend as SessionPersistenceBackend)
              .flushSessionChecked();
        }
        await _pushAccounts[id]?.prepareLogout();
      } catch (_) {
        if (controller.backend is SignOutIntentBackend) {
          throw const PendingSignOutFailure();
        }
        rethrow;
      }
      LogoutCleanupFailure? cleanupFailure;
      try {
        await controller.backend.logout();
      } on LogoutCleanupFailure catch (error) {
        // Revocation succeeded. Detach this owner before retrying local work.
        cleanupFailure = error;
      } catch (_) {
        if (controller.backend is SignOutIntentBackend) {
          throw const PendingSignOutFailure();
        }
        rethrow;
      }
      await _refreshArchives();
      if (_activeId == id) _unbindAttachmentDrops();
      controller.attachmentDrops.invalidate();
      // Logout has invalidated the account. Complete every local cleanup and
      // leave the authenticated UI even if a native owner rejects disposal.
      // Detach the widgets and navigation listeners before disposing their owner.
      if (mounted) {
        setState(() {
          _pushAccounts.remove(id)?.dispose();
          _accounts.remove(id);
          _savedAccounts.remove(id);
          _accountErrors.remove(id);
          if (cleanupFailure != null) {
            _savedAccounts[id] = AccountRestoreRequest(
              id: id,
              userId: controller.backend.userId,
              restore: () async => null,
              // This owner has already revoked the session. Its retry completes local teardown.
              removeSavedSignIn: controller.backend.logout,
            );
            _accountCleanups[id] = (
              retry: controller.backend.logout,
              prepareLocalRemoval: null,
            );
            _accountErrors[id] = cleanupFailure.message;
          }
          if (_activeId == id) _activeId = null;
          _syncViews();
        });
      }
      for (final cleanup in <Future<void> Function()>[
        account.reads.dispose,
        if (controller.backend is NotificationBackend)
          () => _notificationRouter.remove(id, logout: true),
        controller.dispose,
      ]) {
        try {
          await cleanup();
        } catch (_) {
          // Logout succeeded; no live account can remain attached to the UI.
        }
      }
      _notificationRouterAccountIds.remove(id);
      _queuePreferences();
    } finally {
      _signingOut.remove(id);
      _pushAccounts[id]?.resumeAfterFailedLogout();
      if (mounted) setState(_syncViews);
    }
  }

  Future<void> _retryLogoutCleanup() async {
    final cleanup = _logoutCleanup;
    if (cleanup == null || _retryingLogoutCleanup) return;
    setState(() => _retryingLogoutCleanup = true);
    try {
      await cleanup();
      if (mounted) {
        setState(() {
          _logoutCleanup = null;
          _restoreError = null;
          _syncSettingsAvailability();
        });
      }
    } catch (_) {
      // Remain visibly signed out; retry never restores the revoked backend.
    } finally {
      if (mounted) setState(() => _retryingLogoutCleanup = false);
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _conversationCache.clear();
    _notificationRetry?.cancel();
    _windowAppearanceGeneration++;
    unawaited(_displayEvents?.cancel());
    unawaited(_unclaimedDrops?.cancel());
    _closePendingBackend();
    widget.quitPresentation.dispose();
    _aboutMenu.dispose();
    _settingsMenu.dispose();
    _settingsAppearance.dispose();
    _settingsExperimental.dispose();
    _settingsAppearanceUnavailable.dispose();
    _auxiliaryWindowsBlocked.dispose();
    _eraseRetry?.cancel();
    _timeZoneSharing.pendingRemovals.removeListener(_publishTimeZoneRemovals);
    _timeZoneSharing.dispose();
    widget.windows?.removeListener(_windowsChanged);
    widget.windows?.dispose();
    _unbindAttachmentDrops();
    _lifecycle.dispose();
    _preferenceWriter.removeListener(_preferencesChanged);
    _preferenceWriter.dispose();
    _revealRoute?.call();
    _mobilePush?.dispose();
    for (final account in _pushAccounts.values) {
      account.dispose();
    }
    _navigation.removeListener(_routeMobilePush);
    _navigation.removeListener(_navigationChanged);
    _navigation.dispose();
    unawaited(_notificationRouter.dispose().catchError((Object _) {}));
    for (final account in _accounts.values) {
      unawaited(account.reads.dispose().catchError((Object _) {}));
      unawaited(account.controller.dispose().catchError((Object _) {}));
    }
    super.dispose();
  }

  void _bindAttachmentDrops(ChatController controller) {
    _unbindAttachmentDrops();
    _dropOwner = controller;
    controller.attachmentDrops.addListener(_publishAttachmentDrops);
    _publishAttachmentDrops();
  }

  void _publishAttachmentDrops() {
    final destination = _dropOwner?.attachmentDrops.current;
    unawaited(
      widget.desktopServices
          .setAttachmentDropContext(
            context: destination?.context,
            epoch: destination?.epoch ?? 0,
          )
          .catchError((Object _) {}),
    );
  }

  /// Native code keeps a dropped file open until it is closed. A composer
  /// takes only a drop for its account's current destination, which can move
  /// on before the drop arrives, so close the files of any other drop here.
  void _closeUnclaimedDrop(os.DesktopEvent event) {
    if (event is! DesktopFilesDropped) return;
    final drop = event.context;
    for (final account in _accounts.values) {
      final drops = account.controller.attachmentDrops;
      final current = drops.current;
      if (current != null &&
          drops.accepts(
            target: current.target,
            context: drop.context,
            epoch: drop.epoch,
          )) {
        return;
      }
    }
    for (final file in event.files) {
      unawaited(file.close().catchError((Object _) {}));
    }
  }

  void _unbindAttachmentDrops() {
    _dropOwner?.attachmentDrops.removeListener(_publishAttachmentDrops);
    _dropOwner = null;
    _publishAttachmentDrops();
  }

  void _setAppearance(AppearancePreferences value) {
    if (_exitPending || _appearanceUnavailable != null) return;
    // Cached rooms may hold deleted messages' text, which turning the setting
    // off erases.
    if (_appearance.showDeletedMessages && !value.showDeletedMessages) {
      _conversationCache.clear();
    }
    _conversationCache.maxBytes = value.conversationCacheLimit.bytes;
    setState(() => _appearance = value);
    _applyWarmRooms();
    _settingsAppearance.value = value;
    _preferences = (_preferences ?? const AppPreferences()).copyWith(
      appearance: value,
    );
    _controller?.saveAppearance(value);
    _queuePreferences();
    _syncWindowAppearance();
  }

  void _setExperimental(ExperimentalPreferences value) {
    if (_exitPending || _appearanceUnavailable != null) return;
    _settingsExperimental.value = value;
    _preferences = (_preferences ?? const AppPreferences()).copyWith(
      experimental: value,
    );
    for (final account in _accounts.values) {
      account.controller.threadNames.setEnabled(value.threadNames);
    }
    _queuePreferences();
  }

  void _setLayout({
    required double sidebarWidth,
    required double usernameWidth,
  }) {
    _preferences = (_preferences ?? const AppPreferences()).copyWith(
      sidebarWidth: sidebarWidth,
      usernameWidth: usernameWidth,
    );
    _controller?.saveLayout(
      sidebarWidth: sidebarWidth,
      usernameWidth: usernameWidth,
    );
    _queuePreferences();
  }

  void _queuePreferences() {
    if (_preferences == null || _exitPending) return;
    final preferred = _preferredRestoreAccount;
    final keepPreferred =
        preferred != null &&
        _openingAccounts.contains(preferred) &&
        !_hasInteracted;
    final next = _preferences!.copyWith(
      grouped: _navigation.grouped,
      recentRoomsFirst: _navigation.recentRoomsFirst,
      // The first ready chat is provisional while the saved choice opens.
      selectedAccountId: keepPreferred ? preferred : _activeId,
      selectedSpaceAccountId: _navigation.preferredSpace?.accountId,
      selectedSpaceId: _navigation.preferredSpace?.spaceId,
    );
    _preferences = next;
    if (!_persistPreferences) return;
    _preferenceWriter.schedule(next);
  }

  Future<void> _flushPreferences() =>
      _persistPreferences ? _preferenceWriter.flush() : Future.value();

  void _preferencesChanged() {
    if (mounted) setState(() {});
  }

  Future<void> _addAccount() async {
    final context = _navigator.currentContext;
    if (context == null || _addingAccount || _exitPending) return;
    final navigator = Navigator.of(context);
    _addingAccount = true;
    final reveal = _controller?.obscureConversation();
    late final CupertinoPageRoute<void> route;
    void closeRoute() {
      if (!route.isActive) return;
      if (route.isCurrent) {
        navigator.pop();
      } else {
        // About may have opened while sign-in was in flight. Close only the
        // login route and let the dialog keep covering the new conversation.
        navigator.removeRoute(route);
      }
    }

    route = CupertinoPageRoute<void>(
      builder: (context) => LoginScreen(
        signIn: widget.signIn ?? NativeBackend.login,
        browserAttempt: widget.browserAttempt,
        onAbout: _requestAbout,
        onCancel: closeRoute,
        onSignInFailed: _signInFailed,
        onSignedIn: (backend) {
          if (!mounted) {
            unawaited(backend.shutdown().catchError((Object _) {}));
            return;
          }
          setState(() {
            _userNavigated = true;
            _attach(backend);
          });
          closeRoute();
        },
      ),
    );
    try {
      await navigator.push<void>(route);
    } finally {
      _addingAccount = false;
      reveal?.call();
      _routeMobilePush();
    }
  }

  GlassThemeData get _windowTheme => bloatGlassTheme(_appearance).copyWith(
    reduceTransparency:
        _appearance.reduceTransparency ||
        (_displayPreferences?.reduceTransparency ?? false),
  );

  void _watchDisplayPreferences() {
    if (defaultTargetPlatform != TargetPlatform.iOS &&
        (widget.windows == null ||
            defaultTargetPlatform != TargetPlatform.macOS)) {
      return;
    }
    const desktop = os.DesktopServices();
    unawaited(() async {
      try {
        // Probe the typed service before starting its native event channel.
        // An unavailable embedding keeps the ordinary solid presentation.
        final initial = await desktop.displayPreferences.read();
        if (!mounted) return;
        _setDisplayPreferences(initial);
        var receivedUpdate = false;
        _displayEvents = desktop.events.listen((event) {
          if (event is os.DesktopDisplayPreferencesChanged) {
            receivedUpdate = true;
            _setDisplayPreferences(event.preferences);
          }
        }, onError: (Object _) {});
        // Subscribe before the final snapshot so a concurrent system change
        // cannot be overwritten by an older query response.
        final latest = await desktop.displayPreferences.read();
        if (!receivedUpdate) _setDisplayPreferences(latest);
      } catch (_) {}
    }());
  }

  void _setDisplayPreferences(os.DisplayPreferences preferences) {
    if (!mounted ||
        (_displayPreferences?.reduceTransparency ==
                preferences.reduceTransparency &&
            _displayPreferences?.alwaysShowScrollbars ==
                preferences.alwaysShowScrollbars)) {
      return;
    }
    setState(() => _displayPreferences = preferences);
    _syncWindowAppearance();
  }

  void _syncWindowAppearance() {
    final theme = _windowTheme;
    final windows = widget.windows;
    final glass =
        windows != null &&
        defaultTargetPlatform == TargetPlatform.macOS &&
        _displayPreferences != null &&
        !theme.reduceTransparency &&
        bloatBackgroundGradient(_appearance) == null &&
        !theme.palette.opaqueSurfaces;
    final generation = ++_windowAppearanceGeneration;
    // Cover the native layer before disabling it, and reveal it only after the
    // window host acknowledges installation. A failed request stays readable.
    if (!glass && _nativeBackdrop && mounted) {
      setState(() => _nativeBackdrop = false);
    }
    unawaited(() async {
      try {
        if (windows != null) {
          await windows.setAppearance(
            dark: theme.isDark,
            backgroundArgb: theme.palette.material.toARGB32(),
            glass: glass,
          );
        } else {
          await widget.desktopServices.setWindowAppearance(
            dark: theme.isDark,
            backgroundArgb: theme.palette.material.toARGB32(),
          );
        }
        if (mounted &&
            generation == _windowAppearanceGeneration &&
            _nativeBackdrop != glass) {
          setState(() => _nativeBackdrop = glass);
        }
      } catch (_) {
        if (mounted &&
            generation == _windowAppearanceGeneration &&
            _nativeBackdrop) {
          setState(() => _nativeBackdrop = false);
        }
      }
    }());
  }

  void _retryAccount(String id) {
    final request = _savedAccounts[id];
    if (request != null && !_exitPending) unawaited(_restoreAccount(request));
  }

  Future<void> _removeAccount(String id) async {
    if (_accounts.containsKey(id) ||
        _openingAccounts.contains(id) ||
        !_signingOut.add(id)) {
      return;
    }
    if (mounted) setState(_syncViews);
    try {
      final remove = _savedAccounts[id]?.removeSavedSignIn;
      if (remove == null) {
        throw const ChatFailure(
          'This saved sign-in could not be removed. Retry opening the account.',
        );
      }
      await _accountCleanups[id]?.prepareLocalRemoval?.call();
      await remove();
      await _refreshArchives();
      _savedAccounts.remove(id);
      _accountCleanups.remove(id);
      _accountErrors.remove(id);
      _notificationRouterAccountIds.remove(id);
      try {
        await _mobilePush?.clear(id);
      } catch (_) {
        throw const ChatFailure(
          'The saved sign-in was removed. Its delivered alerts could not be cleared from Notification Center.',
        );
      } finally {
        await _notificationRouter.remove(id, logout: true);
        // Removal is local and cannot withdraw the account's pusher. With no
        // account left, withdrawing the device token lets the gateway retire
        // it; with others left, the shared token must keep working.
        if (_savedAccounts.isEmpty && _accounts.isEmpty) {
          await _mobilePush?.unregister().catchError((Object _) {});
        }
      }
    } finally {
      _signingOut.remove(id);
      if (mounted) setState(_syncViews);
      _queuePreferences();
    }
  }

  Future<void> _confirmRemoveAccount(AccountRestoreRequest account) async {
    final context = _navigator.currentContext;
    if (context == null) return;
    final remove = await showBloatDialog<bool>(
      context: context,
      builder: (context) => BloatDialog(
        title: const Text('Remove saved sign-in?'),
        content: Text(
          'Remove ${account.userId} from Bloat on this device? Encrypted local history is retained. This does not revoke the session on the server.',
        ),
        actions: [
          BloatTextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          BloatButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Remove saved sign-in'),
          ),
        ],
      ),
    );
    if (remove != true || !mounted) return;
    try {
      await _removeAccount(account.id);
    } catch (error) {
      if (context.mounted) {
        showBloatNotice(
          context,
          error is ChatFailure
              ? error.message
              : 'Could not remove the saved sign-in. Please retry.',
        );
      }
    }
  }

  Widget _unavailableAccounts() => BloatCenteredPage(
    child: SizedBox(
      width: 480,
      child: ListView(
        shrinkWrap: true,
        padding: const EdgeInsets.all(24),
        children: [
          const BloatMark(size: 48),
          for (final entry in _savedAccounts.values) ...[
            const SizedBox(height: 24),
            Text(entry.userId),
            const SizedBox(height: 8),
            Text(
              _signingOut.contains(entry.id)
                  ? 'Removing saved sign-in…'
                  : _accountErrors[entry.id] ?? 'Opening account…',
            ),
            const SizedBox(height: 8),
            if (_openingAccounts.contains(entry.id) ||
                _signingOut.contains(entry.id))
              const BloatActivityIndicator()
            else
              // Wraps on a phone or with large text instead of overflowing.
              Wrap(
                spacing: 12,
                runSpacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  BloatButton(
                    onPressed: () => _retryAccount(entry.id),
                    child: const Text('Retry'),
                  ),
                  BloatTextButton(
                    onPressed: () => _confirmRemoveAccount(entry),
                    child: const Text('Remove saved sign-in'),
                  ),
                ],
              ),
          ],
          if (_hasArchiveSearch)
            BloatTextButton(
              onPressed: _openArchives,
              child: const Text('Search archived messages'),
            ),
          const SizedBox(height: 24),
          BloatTextButton(
            onPressed: _addAccount,
            child: const Text('Add another account'),
          ),
        ],
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final glass = _windowTheme;
    final currentNavigation = (
      account: _activeId,
      intent: _navigation.navigationIntent,
    );
    final main = BloatApplication(
      title: 'Bloat',
      nativeWindow: widget.windows != null,
      nativeBackdrop: _nativeBackdrop,
      alwaysShowScrollbars: _displayPreferences?.alwaysShowScrollbars ?? false,
      navigatorKey: _navigator,
      navigatorObservers: [_routes],
      theme: bloatTheme(
        glass.brightness,
        preferences: _appearance,
        glass: glass,
      ),
      builder: (context, child) {
        final content = CallbackShortcuts(
          bindings: {
            desktopShortcut(LogicalKeyboardKey.comma): _requestSettings,
          },
          child: MediaQuery(
            data: MediaQuery.of(context).copyWith(
              disableAnimations:
                  _appearance.reduceMotion ||
                  MediaQuery.disableAnimationsOf(context),
            ),
            child: Stack(
              fit: StackFit.expand,
              children: [
                AccountNavigationScope(
                  navigation: _navigation,
                  child: AppearanceUpdates(
                    onChanged: _setAppearance,
                    child: child!,
                  ),
                ),
                if (_preferenceWarning != null && !_exitPending)
                  _preferenceNotice(),
                if (_reopening)
                  const BloatCenteredPage(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        CupertinoActivityIndicator(),
                        SizedBox(height: 12),
                        Text('Finishing an earlier save…'),
                      ],
                    ),
                  ),
              ],
            ),
          ),
        );
        return defaultTargetPlatform == TargetPlatform.iOS
            ? MobileDisplayFeatures(child: content)
            : content;
      },
      home: ExcludeFocus(
        excluding: _exitPending,
        child: AbsorbPointer(
          absorbing: _exitPending,
          child: _restoring
              ? const BloatCenteredPage(child: BloatActivityIndicator())
              : _restoreError != null
              ? BloatCenteredPage(
                  child: SizedBox(
                    width: 400,
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const BloatMark(size: 48),
                        const SizedBox(height: 24),
                        Text(_restoreError!, textAlign: TextAlign.center),
                        const SizedBox(height: 20),
                        BloatButton(
                          onPressed: _retryingLogoutCleanup
                              ? null
                              : _logoutCleanup != null
                              ? _retryLogoutCleanup
                              : _restore,
                          child: const Text('Retry'),
                        ),
                      ],
                    ),
                  ),
                )
              : _controller != null
              ? mobilePlatform
                    ? MobileShell(
                        onSettings: (section, select, [accountId]) =>
                            _requestSettings(
                              section: section,
                              accountId: accountId,
                              onMobileDestination: select,
                            ),
                        push: _pushAccounts[_activeId],
                        reveal: _revealedPush == currentNavigation
                            ? _mobileReveal
                            : 0,
                        controller: _controller!,
                        navigation: _navigation,
                        onAddAccount: _addAccount,
                        onRetryAccount: _retryAccount,
                        retryReadForAccount: (id) {
                          final reads = _accounts[id]?.reads;
                          return reads != null && reads.canRetry
                              ? reads.retry
                              : null;
                        },
                        onRemoveAccount: (id) {
                          final request = _savedAccounts[id];
                          if (request != null) {
                            unawaited(_confirmRemoveAccount(request));
                          }
                        },
                        onLogout: _logout,
                      )
                    : DesktopShell(
                        controller: _controller!,
                        navigation: _navigation,
                        onAddAccount: _addAccount,
                        onLogoutAccount: _logoutAccount,
                        onRemoveAccount: _removeAccount,
                        onRetryAccount: _retryAccount,
                        notificationsForAccount: (id) =>
                            _accounts[id]?.notifications,
                        sidebarWidth: _preferences?.sidebarWidth,
                        usernameWidth: _preferences?.usernameWidth,
                        onLayoutChanged: _setLayout,
                        onAbout: _requestAbout,
                        onSettings: (section, accountId) => _requestSettings(
                          section: section,
                          accountId: accountId,
                        ),
                        notifications: _notifications,
                        reads: _active?.reads,
                        onLogout: _logout,
                        appearance: _appearance,
                        onAppearanceChanged: _setAppearance,
                        onToggleTheme: () => _setAppearance(
                          _appearance.copyWith(
                            palette: glass.isDark
                                ? BloatPalette.light
                                : BloatPalette.dark,
                            customThemeId: () => null,
                          ),
                        ),
                      )
              : _savedAccounts.isNotEmpty
              ? _unavailableAccounts()
              : LoginScreen(
                  onArchives: _hasArchiveSearch ? _openArchives : null,
                  onAbout: _requestAbout,
                  browserAttempt: widget.browserAttempt,
                  signIn: widget.signIn ?? NativeBackend.login,
                  onSignInFailed: _signInFailed,
                  onSignedIn: (backend) => setState(() => _attach(backend)),
                ),
        ),
      ),
    );
    final windows = widget.windows;
    if (windows == null) {
      return defaultTargetPlatform == TargetPlatform.iOS
          ? FoldLayoutScope(child: main)
          : main;
    }
    return windows.buildWindows(
      main: main,
      settings: BloatApplication(
        title: 'Bloat Settings',
        nativeWindow: true,
        nativeBackdrop: _nativeBackdrop,
        alwaysShowScrollbars:
            _displayPreferences?.alwaysShowScrollbars ?? false,
        navigatorKey: _settingsNavigator,
        theme: bloatTheme(
          glass.brightness,
          preferences: _appearance,
          glass: glass,
        ),
        builder: (context, child) => _auxiliaryWindowContent(
          context,
          child!,
          showPreferenceWarning: true,
        ),
        home: SettingsPanel(
          experimental: _settingsExperimental,
          onExperimentalChanged: _setExperimental,
          key: _settingsPanel,
          standalone: true,
          onDismiss: () => unawaited(_closeSettingsWindow()),
          appearance: _settingsAppearance,
          appearanceUnavailable: _settingsAppearanceUnavailable,
          onAppearanceChanged: _setAppearance,
          navigation: _navigation,
          notificationsForAccount: (id) => _accounts[id]?.notifications,
          initialSection: _settingsSection,
          initialAccountId: _settingsAccountId,
        ),
      ),
      about: BloatApplication(
        title: 'About Bloat',
        nativeWindow: true,
        nativeBackdrop: _nativeBackdrop,
        alwaysShowScrollbars:
            _displayPreferences?.alwaysShowScrollbars ?? false,
        navigatorKey: _aboutNavigator,
        theme: bloatTheme(
          glass.brightness,
          preferences: _appearance,
          glass: glass,
        ),
        builder: (context, child) => _auxiliaryWindowContent(context, child!),
        home: LicensesPanel(
          standalone: true,
          viewId: windows.aboutViewId,
          onDismiss: () => unawaited(_closeAboutWindow()),
        ),
      ),
    );
  }

  Widget _auxiliaryWindowContent(
    BuildContext context,
    Widget child, {
    bool showPreferenceWarning = false,
  }) => CallbackShortcuts(
    bindings: {desktopShortcut(LogicalKeyboardKey.comma): _requestSettings},
    child: MediaQuery(
      data: MediaQuery.of(context).copyWith(
        disableAnimations:
            _appearance.reduceMotion || MediaQuery.disableAnimationsOf(context),
      ),
      child: ValueListenableBuilder<bool>(
        valueListenable: _auxiliaryWindowsBlocked,
        builder: (_, blocked, child) => ExcludeFocus(
          excluding: blocked,
          child: AbsorbPointer(absorbing: blocked, child: child),
        ),
        child: Stack(
          fit: StackFit.expand,
          children: [
            child,
            if (showPreferenceWarning &&
                _preferenceWarning != null &&
                !_exitPending)
              _preferenceNotice(),
          ],
        ),
      ),
    ),
  );

  Widget _preferenceNotice() => BloatOverlayAlignment(
    alignment: Alignment.topCenter,
    child: SafeArea(
      child: BloatTextButton(
        onPressed: () =>
            unawaited(_flushPreferences().catchError((Object _) {})),
        child: Text('$_preferenceWarning Tap to retry.'),
      ),
    ),
  );
}
