import 'dart:async';

import '../core/account_backend.dart';
import '../core/chat_controller.dart';
import '../core/notification_coordinator.dart';
import '../core/read_coordinator.dart';
import '../platform/desktop_services.dart';

enum QuitDecision { keepOpen, discard, retry }

/// Reopening can cancel preparation, but cannot undo native commit.
class QuitIntent {
  bool reopenRequested = false;
  void check() {
    if (reopenRequested) throw const _QuitReopened();
  }
}

class _QuitReopened implements Exception {
  const _QuitReopened();
}

/// The production persistence/exit path, shared by the app and headless native
/// quit acceptance. Explicit user quit also has a native process deadline;
/// checked preparation remains useful while that brief save window is open.
const quitLatencyBudget = Duration(milliseconds: 300);

class QuitCoordinator {
  QuitCoordinator({
    required this.controller,
    required this.onSaveFailure,
    this.reads,
    this.notifications,
    this.desktop = const DesktopServices(),
    this.onCommitted,
    this.onPreparing,
    this.intent,
    this.disposeDesktop = true,
    this.waitForSends = true,
  });

  final ChatController? controller;
  final ReadCoordinator? reads;
  final NotificationCoordinator? notifications;
  final DesktopServices desktop;
  final Future<QuitDecision> Function(Object failure) onSaveFailure;
  final void Function()? onCommitted;
  final Future<void> Function()? onPreparing;
  final QuitIntent? intent;
  final bool disposeDesktop;
  final bool waitForSends;
  Future<void>? cleanup;
  final _cleanupSteps = <Future<void> Function()>[];
  Future<void>? _cleaning;

  /// Retain the old owners until every cleanup succeeds. A committed reopen
  /// can retry failed steps without repeating successful owner disposal.
  Future<void> finishCleanup() =>
      _cleaning ??= _finishCleanup().whenComplete(() => _cleaning = null);

  Future<void> _finishCleanup() async {
    Object? firstError;
    StackTrace? firstStack;
    await Future.wait<void>([
      for (final step in _cleanupSteps.toList())
        () async {
          try {
            await step();
            _cleanupSteps.remove(step);
          } catch (error, stack) {
            firstError ??= error;
            firstStack ??= stack;
          }
        }(),
    ]);
    if (firstError != null) Error.throwWithStackTrace(firstError!, firstStack!);
  }

  Future<bool> run() async {
    final owner = controller;
    final reveal = owner?.obscureConversation();
    var exiting = false;
    try {
      while (true) {
        final backend = owner?.backend;
        try {
          intent?.check();
          await onPreparing?.call();
          reads?.pause();
          await notifications?.pauseForQuit();
          await owner?.prepareWorkspaceShutdown(waitForSends: waitForSends);
          intent?.check();
          await owner?.flushLocalStateChecked();
          intent?.check();
          if (backend is ProcessExitBackend) {
            await (backend as ProcessExitBackend).prepareProcessExit();
            intent?.check();
            await owner?.prepareWorkspaceShutdown(waitForSends: waitForSends);
            owner?.freezeWorkspaceForShutdown();
            await owner?.flushLocalStateChecked();
            intent?.check();
            (backend as ProcessExitBackend).commitProcessExit();
          } else if (backend is CheckedShutdownBackend) {
            await (backend as CheckedShutdownBackend).prepareShutdownChecked();
            intent?.check();
            await owner?.prepareWorkspaceShutdown(waitForSends: waitForSends);
            owner?.freezeWorkspaceForShutdown();
            await owner?.flushLocalStateChecked();
            intent?.check();
            await (backend as CheckedShutdownBackend).commitShutdown();
          } else if (backend is SessionPersistenceBackend) {
            await (backend as SessionPersistenceBackend).flushSessionChecked();
            await owner?.prepareWorkspaceShutdown(waitForSends: waitForSends);
            owner?.freezeWorkspaceForShutdown();
            await owner?.flushLocalStateChecked();
            intent?.check();
          } else {
            owner?.freezeWorkspaceForShutdown();
            await owner?.flushLocalStateChecked();
            intent?.check();
          }
          break;
        } catch (error) {
          var failure = error;
          if (backend is ProcessExitBackend) {
            try {
              await (backend as ProcessExitBackend).cancelProcessExit();
            } catch (cancelError) {
              failure = cancelError;
            }
          } else if (backend is CheckedShutdownBackend) {
            try {
              await (backend as CheckedShutdownBackend).cancelShutdown();
            } catch (cancelError) {
              failure = cancelError;
            }
          }
          owner?.cancelWorkspaceShutdown();
          reads?.resume();
          if (failure is _QuitReopened) return false;
          final action = await onSaveFailure(failure);
          if (action == QuitDecision.discard) {
            owner?.freezeWorkspaceForShutdown();
            await owner?.discardLocalState();
            break;
          }
          if (action != QuitDecision.retry) return false;
        }
      }

      onCommitted?.call();
      // Local saves have completed. Process-exit backends deliberately do not
      // wait for token refresh; full owner teardown runs as cleanup below.
      _cleanupSteps.addAll(<Future<void> Function()>[
        () async {
          await reads?.dispose();
        },
        () async {
          await notifications?.dispose();
        },
        () async {
          await owner?.dispose();
        },
        if (disposeDesktop)
          () async {
            await desktop.invoke<void>('disposeNative');
          },
      ]);
      cleanup = finishCleanup();
      // Process exit need not wait; a reopen after commit must wait for this
      // exact owner to close before attempting restoration in the same process.
      unawaited(cleanup!.catchError((Object _) {}));
      exiting = true;
      return true;
    } finally {
      if (!exiting) {
        owner?.cancelWorkspaceShutdown();
        reads?.resume();
        await notifications?.resumeAfterQuit();
        notifications?.resumePendingOpens();
      }
      reveal?.call();
    }
  }
}
