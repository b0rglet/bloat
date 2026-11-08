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

/// All accounts share the process's native exit deadline. These owners prepare
/// concurrently; adding an account never adds another quit timeout.
class QuitAccount {
  const QuitAccount({required this.controller, this.reads, this.notifications});
  final ChatController controller;
  final ReadCoordinator? reads;
  final NotificationCoordinator? notifications;
}

class QuitCoordinator {
  QuitCoordinator({
    required this.controller,
    required this.onSaveFailure,
    this.reads,
    this.notifications,
    this.desktop = const DesktopServices(),
    this.onCommitted,
    this.onPreparing,
    this.saveAppState,
    this.intent,
    this.disposeDesktop = true,
    this.waitForSends = true,
    this.additionalAccounts = const [],
  });

  final ChatController? controller;
  final ReadCoordinator? reads;
  final NotificationCoordinator? notifications;
  final DesktopServices desktop;
  final Future<QuitDecision> Function(Object failure) onSaveFailure;
  final void Function()? onCommitted;
  final Future<void> Function()? onPreparing;
  final Future<void> Function()? saveAppState;
  final QuitIntent? intent;
  final bool disposeDesktop;
  final bool waitForSends;
  final List<QuitAccount> additionalAccounts;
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

  Future<void> _prepare(QuitAccount account) async {
    final owner = account.controller;
    final backend = owner.backend;
    account.reads?.pause();
    await account.notifications?.pauseForQuit();
    await owner.prepareWorkspaceShutdown(waitForSends: waitForSends);
    intent?.check();
    await owner.flushLocalStateChecked();
    intent?.check();
    if (backend is ProcessExitBackend) {
      await (backend as ProcessExitBackend).prepareProcessExit();
    } else if (backend is CheckedShutdownBackend) {
      await (backend as CheckedShutdownBackend).prepareShutdownChecked();
    } else if (backend is SessionPersistenceBackend) {
      await (backend as SessionPersistenceBackend).flushSessionChecked();
    }
    intent?.check();
    await owner.prepareWorkspaceShutdown(waitForSends: waitForSends);
    owner.freezeWorkspaceForShutdown();
    await owner.flushLocalStateChecked();
    intent?.check();
  }

  Future<void> _cancel(QuitAccount account) async {
    final backend = account.controller.backend;
    try {
      if (backend is ProcessExitBackend) {
        await (backend as ProcessExitBackend).cancelProcessExit();
      } else if (backend is CheckedShutdownBackend) {
        await (backend as CheckedShutdownBackend).cancelShutdown();
      }
    } finally {
      account.controller.cancelWorkspaceShutdown();
      account.reads?.resume();
    }
  }

  Future<bool> run() async {
    final accounts = [
      if (controller case final owner?)
        QuitAccount(
          controller: owner,
          reads: reads,
          notifications: notifications,
        ),
      ...additionalAccounts,
    ];
    final reveals = [
      for (final account in accounts) account.controller.obscureConversation(),
    ];
    var exiting = false;
    try {
      while (true) {
        try {
          intent?.check();
          await onPreparing?.call();
          await Future.wait([
            ...accounts.map(_prepare),
            if (saveAppState != null) saveAppState!(),
          ]);
          intent?.check();
          // No owner commits until every account's local preparation succeeds.
          await Future.wait(
            accounts.map((account) async {
              final backend = account.controller.backend;
              if (backend is ProcessExitBackend) {
                (backend as ProcessExitBackend).commitProcessExit();
              } else if (backend is CheckedShutdownBackend) {
                await (backend as CheckedShutdownBackend).commitShutdown();
              }
            }),
          );
          break;
        } catch (error) {
          var failure = error;
          await Future.wait(
            accounts.map((account) async {
              try {
                await _cancel(account);
              } catch (cancelError) {
                failure = cancelError;
              }
            }),
          );
          if (error is _QuitReopened || intent?.reopenRequested == true) {
            return false;
          }
          final action = await onSaveFailure(failure);
          if (action == QuitDecision.discard) {
            await Future.wait(
              accounts.map((account) async {
                account.controller.freezeWorkspaceForShutdown();
                await account.controller.discardLocalState();
              }),
            );
            break;
          }
          if (action != QuitDecision.retry) return false;
        }
      }

      onCommitted?.call();
      // Local saves have completed. Process-exit backends deliberately do not
      // wait for token refresh; full owner teardown runs as cleanup below.
      _cleanupSteps.addAll(<Future<void> Function()>[
        for (final account in accounts) ...[
          () async {
            await account.reads?.dispose();
          },
          () async {
            await account.notifications?.dispose();
          },
          account.controller.dispose,
        ],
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
        for (final account in accounts) {
          account.controller.cancelWorkspaceShutdown();
          account.reads?.resume();
        }
        await Future.wait(
          accounts.map((account) async {
            await account.notifications?.resumeAfterQuit();
            account.notifications?.resumePendingOpens();
          }),
        );
      }
      for (final reveal in reveals) {
        reveal();
      }
    }
  }
}
