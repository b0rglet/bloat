import '../../app/glass_widgets.dart';

import 'dart:async';

import '../../app/native_widgets.dart';

import '../../core/chat_controller.dart';
import '../../core/models.dart';

class InvitationView extends StatelessWidget {
  const InvitationView({
    super.key,
    required this.controller,
    required this.invitation,
  });
  final ChatController controller;
  final RoomInvitation invitation;
  void _accept() => unawaited(
    controller.acceptInvitation(invitation).catchError((Object _) {}),
  );
  void _decline() => unawaited(
    controller.declineInvitation(invitation).catchError((Object _) {}),
  );
  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
    valueListenable: controller.roomActions,
    builder: (context, actions, _) {
      final state = actions[invitation.id];
      final busy = state?.busy == true;
      final colors = BloatTheme.of(context).colors;
      return Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(32),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 440),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  CupertinoIcons.envelope_badge,
                  size: 52,
                  color: colors.accent,
                ),
                const SizedBox(height: 24),
                Text(
                  invitation.isDirect
                      ? 'Direct message invitation'
                      : 'Room invitation',
                  style: BloatTheme.of(context).text.labelLarge,
                ),
                const SizedBox(height: 10),
                Text(
                  invitation.name,
                  textAlign: TextAlign.center,
                  style: BloatTheme.of(context).text.headlineSmall,
                ),
                const SizedBox(height: 24),
                Text(
                  'Invited by ${invitation.inviterName.isEmpty ? 'a Matrix user' : invitation.inviterName}',
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 6),
                BloatSelectableText(
                  invitation.inviterId.isEmpty
                      ? 'Sender details are unavailable.'
                      : invitation.inviterId,
                  textAlign: TextAlign.center,
                  style: TextStyle(color: colors.secondaryText, fontSize: 13),
                ),
                const SizedBox(height: 20),
                BloatSelectableText(
                  invitation.id,
                  textAlign: TextAlign.center,
                  style: TextStyle(color: colors.secondaryText, fontSize: 11),
                ),
                if (invitation.encrypted) ...[
                  const SizedBox(height: 14),
                  const Text('Encrypted room'),
                ],
                const SizedBox(height: 26),
                Wrap(
                  alignment: WrapAlignment.center,
                  spacing: 12,
                  runSpacing: 12,
                  children: [
                    BloatSecondaryButton(
                      key: const ValueKey('decline-invitation'),
                      onPressed: busy ? null : _decline,
                      child: const Text('Decline'),
                    ),
                    BloatButton(
                      key: const ValueKey('accept-invitation'),
                      onPressed: busy ? null : _accept,
                      child: const Text('Accept invitation'),
                    ),
                  ],
                ),
                if (busy)
                  Padding(
                    padding: const EdgeInsets.only(top: 20),
                    child: Semantics(
                      liveRegion: true,
                      child: Text('${state!.operation}…'),
                    ),
                  ),
                if (state?.error != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 20),
                    child: Semantics(
                      liveRegion: true,
                      child: Text(
                        state!.error!,
                        textAlign: TextAlign.center,
                        style: TextStyle(color: colors.error),
                      ),
                    ),
                  ),
                const SizedBox(height: 18),
                BloatTextButton(
                  onPressed: busy ? null : controller.closeInvitation,
                  child: const Text('Back to conversations'),
                ),
              ],
            ),
          ),
        ),
      );
    },
  );
}
