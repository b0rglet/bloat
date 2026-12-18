import 'dart:async';

import '../../app/native_widgets.dart';
import '../../core/account_navigation.dart';
import '../../core/call_coordinator.dart';
import '../../core/chat_controller.dart';
import '../../core/models.dart';
import '../threads/conversation_panes.dart';
import 'call_bar.dart';

/// The conversation owns its full call bar. Keep a compact set of controls
/// above the panes for any call whose conversation is no longer visible.
class DesktopCalls extends StatelessWidget {
  const DesktopCalls({super.key, required this.controller, this.navigation});

  final ChatController controller;
  final AccountNavigation? navigation;

  @override
  Widget build(BuildContext context) {
    final nav = navigation;
    if (nav == null) return _account(controller, null);
    return ListenableBuilder(
      listenable: nav,
      builder: (_, _) => Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (final account in nav.accounts)
            if (account.controller case final owner?)
              _account(owner, account.id),
        ],
      ),
    );
  }

  Widget _account(ChatController owner, String? accountId) {
    final calls = owner.calls;
    if (calls == null) return const SizedBox.shrink();
    return ValueListenableBuilder<ActiveCall?>(
      key: ObjectKey(owner),
      valueListenable: calls.active,
      builder: (context, call, _) {
        if (call == null) return const SizedBox.shrink();
        return ListenableBuilder(
          listenable: Listenable.merge([
            owner.rooms,
            owner.selection,
            owner.invitation,
            owner.threadSidebarOpen,
            owner.inspectorBusy,
          ]),
          builder: (context, _) => LayoutBuilder(
            builder: (context, constraints) {
              final compact =
                  constraints.maxWidth < ConversationPanes.compactWidth;
              final covered = owner.threadSidebarOpen.value && compact;
              if (owner == controller &&
                  owner.selection.value?.id == call.roomId &&
                  owner.invitation.value == null &&
                  !covered) {
                return const SizedBox.shrink();
              }
              final room = owner.rooms.value
                  .where((item) => item.id == call.roomId)
                  .firstOrNull;
              final name = room?.name ?? call.roomId;
              return BackgroundCallBar(
                calls: calls,
                call: call,
                label: navigation?.multiple == true
                    ? '$name · ${owner.backend.userId}'
                    : name,
                onReturn: room == null || owner.inspectorBusy.value
                    ? null
                    : () => unawaited(
                        _open(context, owner, accountId, room, compact),
                      ),
              );
            },
          ),
        );
      },
    );
  }

  Future<void> _open(
    BuildContext context,
    ChatController owner,
    String? accountId,
    ChatRoom room,
    bool compact,
  ) async {
    try {
      final opening = accountId == null
          ? owner.selectRoom(room)
          : navigation!.openRoom((accountId: accountId, roomId: room.id));
      // Selection is synchronous. Avoid closing an inspector the user opened
      // later while waiting for history to load.
      if (compact) owner.revealCallRoom(room);
      await opening;
    } catch (error) {
      if (context.mounted) {
        showBloatNotice(
          context,
          error is ChatFailure
              ? error.message
              : 'Could not return to the call.',
        );
      }
    }
  }
}
