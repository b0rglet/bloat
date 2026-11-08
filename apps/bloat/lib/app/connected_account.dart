import 'package:flutter/foundation.dart';

import '../core/chat_backend.dart';
import '../core/chat_controller.dart';
import '../core/read_state.dart';
import '../core/notification_coordinator.dart';
import '../core/read_coordinator.dart';
import '../platform/desktop_services.dart';

/// A catalog entry can restore independently without holding up another account.
class AccountRestoreRequest {
  const AccountRestoreRequest({
    required this.id,
    required this.userId,
    required this.restore,
    this.removeSavedSignIn,
  });
  final String id, userId;
  final Future<ChatBackend?> Function() restore;
  final Future<void> Function()? removeSavedSignIn;
}

/// Lifetime belongs to the app, never to the currently mounted conversation.
class ConnectedAccount {
  ConnectedAccount(this.id, this.controller, DesktopServices desktop)
    : reads = ReadCoordinator(controller, desktop: desktop) {
    hide();
  }

  final String id;
  final ChatController controller;
  final ReadCoordinator reads;
  NotificationCoordinator? notifications;
  VoidCallback? _reveal;

  void hide() {
    _reveal ??= controller.obscureConversation();
    _clearVisibility();
  }

  void show() {
    if (_reveal == null) return;
    // A report from the last time this account was displayed must not start a
    // read dwell before its newly mounted conversation reports visibility.
    _clearVisibility();
    final reveal = _reveal;
    _reveal = null;
    reveal?.call();
  }

  void _clearVisibility() {
    for (final pane in [controller, ?controller.threadPanel.value]) {
      pane.visibility.value = const ConversationVisibility();
      pane.supplementalVisibility.value = const ConversationVisibility();
      pane.viewAtLiveEnd.value = false;
    }
  }
}
