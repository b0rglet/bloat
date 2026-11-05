import '../core/appearance.dart';
import 'glass_widgets.dart';

import 'dart:async';
import 'dart:ui' show AppExitResponse;

import 'native_widgets.dart';
import 'quit_coordinator.dart';

import '../core/chat_backend.dart';
import '../core/account_backend.dart';
import '../core/account_lifecycle.dart';
import '../core/chat_controller.dart';
import '../core/models.dart';
import '../core/native_backend.dart';
import '../core/preview_backend.dart';
import '../core/notification_coordinator.dart';
import '../core/read_coordinator.dart';
import '../features/auth/login_screen.dart';
import '../features/about/licenses_panel.dart';
import '../platform/about_menu.dart';
import '../platform/desktop_services.dart';
import '../platform/quit_presentation.dart';
import 'desktop_shell.dart';

class BloatApp extends StatefulWidget {
  const BloatApp({
    super.key,
    this.initialBackend,
    this.restoreSession,
    this.signIn,
    this.browserAttempt,
    this.desktopServices = const DesktopServices(),
    this.quitPresentation = const QuitPresentation(),
  });
  final ChatBackend? initialBackend;
  final Future<ChatBackend?> Function()? restoreSession;
  final SignIn? signIn;
  final BrowserLoginAttempt Function()? browserAttempt;
  final DesktopServices desktopServices;
  final QuitPresentation quitPresentation;

  @override
  State<BloatApp> createState() => _BloatAppState();
}

class _BloatAppState extends State<BloatApp> {
  ChatController? _controller;
  NotificationCoordinator? _notifications;
  ReadCoordinator? _reads;
  ChatController? _dropOwner;
  bool _restoring = true;
  String? _restoreError;
  Future<void> Function()? _logoutCleanup;
  bool _retryingLogoutCleanup = false;
  AppearancePreferences _appearance = const AppearancePreferences();
  late final AppLifecycleListener _lifecycle;
  final _navigator = GlobalKey<NavigatorState>();
  Future<AppExitResponse>? _exiting;
  bool _exitPending = false;
  QuitIntent? _quitIntent;
  bool _reopening = false;
  bool _restartAfterQuit = false;
  bool _quitFailureVisible = false;
  Future<void> Function()? _quitCleanup;
  Future<void>? _restoration;
  ChatBackend? _pendingBackend;
  bool _exitApproved = false;
  bool _aboutOpen = false;
  VoidCallback? _revealAbout;
  final _aboutMenu = AboutMenu();

  bool _requestAbout() {
    final context = _navigator.currentContext;
    if (!mounted || _exitPending || context == null) return false;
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

  Future<AppExitResponse> _requestExit() {
    if (_exiting != null) return _exiting!;
    if (_restartAfterQuit) {
      // A fresh user quit must still end the process while the old owner is
      // closing. System requests retain the checked restoration transition.
      return _exitDuringRestoration();
    }
    _quitIntent = QuitIntent();
    setState(() => _exitPending = true);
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
              _exitPending = false;
              _reopening = false;
              _attachPendingBackend();
            });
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
      reads: _reads,
      notifications: _notifications,
      desktop: widget.desktopServices,
      onCommitted: _unbindAttachmentDrops,
      onSaveFailure: (failure) async {
        if (intent.reopenRequested) return QuitDecision.keepOpen;
        // Explicit quit has a short native deadline. Do not reopen the app or
        // wait for a dialog when its best-effort local save fails.
        if (userInitiated) return QuitDecision.discard;
        return _quitFailure(failure);
      },
      onPreparing: widget.quitPresentation.begin,
      intent: intent,
      // A reopen arriving during commit may restore in this process. The OS
      // plugin's dispose is permanent; AppKit tears it down on actual exit.
      disposeDesktop: false,
    );
    final committed = await quit.run();
    if (committed && !intent.reopenRequested) return AppExitResponse.exit;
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
      _controller = null;
      _reads = null;
      _notifications = null;
    });
    await _restore();
    if (!mounted || _exitApproved) return;
    setState(() {
      _restartAfterQuit = false;
      _exitPending = false;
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
    _syncWindowAppearance();
    _lifecycle = AppLifecycleListener(onExitRequested: _requestExit);
    widget.quitPresentation.attach(_reopenDuringQuit);
    _aboutMenu.attach(_requestAbout);
    if (widget.initialBackend != null) {
      _attach(widget.initialBackend!);
    } else if (const bool.fromEnvironment('BLOAT_PREVIEW')) {
      _attach(PreviewBackend());
    } else {
      unawaited(_restore());
    }
  }

  void _attach(ChatBackend backend) {
    if (_exitPending) {
      // A login/restore may complete after quit captured its account owner.
      // Retain it for cancellation, or close it if exit was already approved.
      if (_exitApproved) {
        unawaited(backend.shutdown().catchError((Object _) {}));
      } else {
        _pendingBackend = backend;
      }
      return;
    }
    final controller = ChatController(backend);
    _controller = controller;
    if (_aboutOpen) {
      // A restore or sign-in may finish while About is covering the window.
      // Transfer its visibility hold before starting reads and notifications.
      _revealAbout?.call();
      _revealAbout = controller.obscureConversation();
    }
    _bindAttachmentDrops(controller);
    _appearance = controller.workspace.appearance;
    _syncWindowAppearance();
    _notifications = NotificationCoordinator(
      controller,
      desktop: widget.desktopServices,
    );
    unawaited(_notifications!.start());
    _reads = ReadCoordinator(controller, desktop: widget.desktopServices);
    unawaited(_reads!.start());
    controller.start();
    _restoring = false;
    _restoreError = null;
  }

  void _attachPendingBackend() {
    final backend = _pendingBackend;
    _pendingBackend = null;
    if (backend != null) _attach(backend);
  }

  void _closePendingBackend() {
    final backend = _pendingBackend;
    _pendingBackend = null;
    unawaited(backend?.shutdown().catchError((Object _) {}));
  }

  Future<void> _finishQuitCleanup() async {
    if (_quitCleanup == null) return;
    await _quitCleanup!();
    _quitCleanup = null;
    try {
      await widget.desktopServices.invoke<void>('suspendNotifications', {
        'suspended': false,
      });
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
    });
    try {
      await _finishQuitCleanup();
      if (_exitApproved) return;
      final backend =
          _pendingBackend ??
          await (widget.restoreSession ?? NativeBackend.restore)();
      if (!mounted) {
        await backend?.shutdown();
        return;
      }
      setState(() {
        if (backend != null) _attach(backend);
        _restoring = false;
      });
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
    }
  }

  Future<void> _logout() async {
    final controller = _controller!;
    if (controller.backend is SignOutIntentBackend) {
      await controller.finishBeforeShutdown(
        (controller.backend as SignOutIntentBackend).markSignOutIntent,
      );
    }
    await controller.flushLocalStateChecked();
    if (controller.backend is SessionPersistenceBackend) {
      await (controller.backend as SessionPersistenceBackend)
          .flushSessionChecked();
    }
    LogoutCleanupFailure? cleanupFailure;
    try {
      await controller.backend.logout();
    } on LogoutCleanupFailure catch (error) {
      // Revocation succeeded. Detach this owner before retrying local work.
      cleanupFailure = error;
    }
    _unbindAttachmentDrops();
    controller.attachmentDrops.invalidate();
    // Logout has invalidated the account. Complete every local cleanup and
    // leave the authenticated UI even if a native owner rejects disposal.
    final reads = _reads;
    final notifications = _notifications;
    _reads = null;
    _notifications = null;
    for (final cleanup in <Future<void> Function()>[
      () async {
        await reads?.dispose();
      },
      () async {
        await notifications?.dispose(logout: true);
      },
      controller.dispose,
    ]) {
      try {
        await cleanup();
      } catch (_) {
        // Logout succeeded; no live account can remain attached to the UI.
      }
    }
    if (mounted) {
      setState(() {
        _controller = null;
        if (cleanupFailure != null) {
          _logoutCleanup = controller.backend.logout;
          _restoreError = cleanupFailure.message;
        }
      });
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
    _closePendingBackend();
    widget.quitPresentation.dispose();
    _aboutMenu.dispose();
    _unbindAttachmentDrops();
    _lifecycle.dispose();
    unawaited(_reads?.dispose().catchError((Object _, StackTrace _) {}));
    unawaited(
      _notifications?.dispose().catchError((Object _, StackTrace _) {}),
    );
    unawaited(_controller?.dispose().catchError((Object _, StackTrace _) {}));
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

  void _unbindAttachmentDrops() {
    _dropOwner?.attachmentDrops.removeListener(_publishAttachmentDrops);
    _dropOwner = null;
    _publishAttachmentDrops();
  }

  void _setAppearance(AppearancePreferences value) {
    setState(() => _appearance = value);
    _controller?.saveAppearance(value);
    _syncWindowAppearance();
  }

  void _syncWindowAppearance() {
    final theme = bloatGlassTheme(_appearance);
    unawaited(
      widget.desktopServices.setWindowAppearance(
        dark: theme.isDark,
        backgroundArgb: theme.palette.material.toARGB32(),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final glass = bloatGlassTheme(_appearance);
    return BloatApplication(
      title: 'Bloat',
      navigatorKey: _navigator,
      theme: bloatTheme(
        glass.brightness,
        preferences: _appearance,
        glass: glass,
      ),
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(
          disableAnimations:
              _appearance.reduceMotion ||
              MediaQuery.disableAnimationsOf(context),
        ),
        child: Stack(
          fit: StackFit.expand,
          children: [
            child!,
            if (_reopening)
              const CupertinoPageScaffold(
                child: Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      CupertinoActivityIndicator(),
                      SizedBox(height: 12),
                      Text('Finishing an earlier save…'),
                    ],
                  ),
                ),
              ),
          ],
        ),
      ),
      home: ExcludeFocus(
        excluding: _exitPending,
        child: AbsorbPointer(
          absorbing: _exitPending,
          child: _restoring
              ? const CupertinoPageScaffold(
                  child: Center(child: BloatActivityIndicator()),
                )
              : _restoreError != null
              ? CupertinoPageScaffold(
                  child: Center(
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
                  ),
                )
              : _controller != null
              ? DesktopShell(
                  controller: _controller!,
                  onAbout: _requestAbout,
                  notifications: _notifications,
                  onLogout: _logout,
                  appearance: _appearance,
                  onAppearanceChanged: _setAppearance,
                  onToggleTheme: () => _setAppearance(
                    _appearance.copyWith(
                      palette: glass.isDark
                          ? BloatPalette.light
                          : BloatPalette.dark,
                    ),
                  ),
                )
              : LoginScreen(
                  onAbout: _requestAbout,
                  browserAttempt: widget.browserAttempt,
                  signIn: widget.signIn ?? NativeBackend.login,
                  onSignedIn: (backend) => setState(() => _attach(backend)),
                ),
        ),
      ),
    );
  }
}
