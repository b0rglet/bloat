import '../../app/account_navigation_scope.dart';
import '../../app/glass_widgets.dart';
import '../../app/native_widgets.dart';
import '../../core/account_navigation.dart';
import '../../core/chat_controller.dart';
import '../../core/matrix_links.dart';
import '../../core/member_directory.dart';
import '../../core/models.dart';
import '../../core/room_management_backend.dart';
import '../timeline/member_avatars.dart';

Future<void> followTimelineLink(
  BuildContext context,
  ChatController controller,
  String link,
) async {
  try {
    await openChatLink(context, controller, link);
  } catch (error) {
    if (context.mounted) {
      showBloatNotice(
        context,
        error is ChatFailure
            ? error.message
            : 'Could not open this Matrix link.',
      );
    }
  }
}

Future<bool> openChatLink(
  BuildContext context,
  ChatController controller,
  String value, {
  VoidCallback? onOpenedHere,
}) async {
  final link = matrixPermalink(value.trim());
  final user = link == null ? null : matrixMentionUser(link);
  final route = ModalRoute.of(context);
  final navigation = AccountNavigationScope.maybeOf(context);
  final navigationIntent = navigation?.navigationIntent;
  final source = navigation?.accounts
      .where(
        (account) =>
            !account.removing &&
            identical(
              account.controller?.accountBackend,
              controller.accountBackend,
            ),
      )
      .firstOrNull;
  final room = controller.selection.value?.id;
  bool current() =>
      context.mounted &&
      route?.isCurrent != false &&
      navigation?.navigationIntent == navigationIntent &&
      controller.selection.value?.id == room;
  if (user == null) {
    bool openedElsewhere = false;
    final openedHere = await controller.openMessageLink(
      link ?? value.trim(),
      isCurrent: current,
      openTarget: source == null
          ? null
          : (room, event) => navigation!.openRoom((
              accountId: source.id,
              roomId: room.id,
            ), eventId: event),
      confirmJoin: (target, stillCurrent) async {
        final reveal = controller.obscureConversation();
        try {
          final choice = await _chooseLinkAccount(
            context,
            controller,
            navigation,
            target.roomId,
            link ?? value,
          );
          if (choice == null || !stillCurrent()) return false;
          final account = choice.existing;
          if (account == null) return true;
          final owner = navigation!.account(account.id);
          if (owner == null ||
              owner.removing ||
              !identical(owner.controller, account.controller)) {
            throw const ChatFailure('That account is no longer available.');
          }
          await navigation.openRoom((
            accountId: account.id,
            roomId: target.roomId,
          ), eventId: target.eventId);
          openedElsewhere = true;
          return false;
        } finally {
          reveal();
        }
      },
    );
    if (openedHere &&
        source == null &&
        context.mounted &&
        route?.isCurrent != false) {
      onOpenedHere?.call();
    }
    return openedHere || openedElsewhere;
  }

  final message = await _showLinkedProfile(context, controller, room, user);
  if (message == true && current()) {
    await controller.startDirectMessage(user);
    if (navigation != null && source != null) {
      final owner = navigation.account(source.id);
      if (navigation.navigationIntent == navigationIntent &&
          owner != null &&
          !owner.removing &&
          identical(owner.controller, source.controller)) {
        navigation.selectAccount(source.id, revealSelection: true);
      }
    } else if (context.mounted && route?.isCurrent != false) {
      onOpenedHere?.call();
    }
  }
  return true;
}

Future<({AccountView? existing})?> _chooseLinkAccount(
  BuildContext context,
  ChatController controller,
  AccountNavigation? navigation,
  String roomId,
  String link,
) {
  final others =
      navigation?.accounts
          .where(
            (account) =>
                !account.removing &&
                !identical(
                  account.controller?.accountBackend,
                  controller.accountBackend,
                ) &&
                account.controller?.rooms.value.any(
                      (room) => room.id == roomId,
                    ) ==
                    true,
          )
          .toList() ??
      const <AccountView>[];
  return showBloatDialog<({AccountView? existing})>(
    context: context,
    builder: (context) => BloatDialog(
      scrollable: true,
      title: Text(others.isEmpty ? 'Join linked room?' : 'Open linked room'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          BloatSelectableText(roomId),
          BloatSelectableText(link),
          const SizedBox(height: 8),
          Text('Join as ${controller.accountBackend.userId}'),
          for (final account in others)
            BloatSecondaryButton(
              onPressed: () => Navigator.pop(context, (existing: account)),
              child: Text('Open as ${account.userId}'),
            ),
        ],
      ),
      actions: [
        BloatTextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        BloatButton(
          onPressed: () => Navigator.pop(context, (existing: null)),
          child: const Text('Join room'),
        ),
      ],
    ),
  );
}

Future<bool?> _showLinkedProfile(
  BuildContext context,
  ChatController controller,
  String? room,
  String user,
) async {
  final backend = controller.accountBackend;
  final directory = backend is MemberDirectoryBackend
      ? (backend as MemberDirectoryBackend).members
      : null;
  late final profile = room == null ? null : directory?.profile(room, user);

  final reveal = controller.obscureConversation();
  try {
    return await showBloatDialog<bool>(
      context: context,
      builder: (context) => BloatDialog(
        title: const Text('User profile'),
        content: FutureBuilder<MemberProfile>(
          future: profile,
          builder: (context, snapshot) {
            final name = snapshot.data?.displayNameFor(user) ?? user;
            return Row(
              children: [
                MemberAvatar(
                  user: user,
                  name: name,
                  room: room,
                  avatar: snapshot.data?.avatarKey,
                  directory: directory,
                  size: 42,
                ),
                const SizedBox(width: 12),
                Flexible(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      if (name != user)
                        Text(name, style: BloatTheme.of(context).text.heading),
                      BloatSelectableText(user),
                    ],
                  ),
                ),
              ],
            );
          },
        ),
        actions: [
          BloatTextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Close'),
          ),
          if (backend is RoomManagementBackend && user != backend.userId)
            BloatButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('Message'),
            ),
        ],
      ),
    );
  } finally {
    reveal();
  }
}

Future<void> showMessageLinkDialog(
  BuildContext context,
  ChatController controller, {
  VoidCallback? onOpened,
}) async {
  final reveal = controller.obscureConversation();
  try {
    await showBloatDialog<void>(
      context: context,
      builder: (_) => _MessageLinkDialog(controller, onOpened),
    );
  } finally {
    reveal();
  }
}

class _MessageLinkDialog extends StatefulWidget {
  const _MessageLinkDialog(this.controller, this.onOpened);
  final ChatController controller;
  final VoidCallback? onOpened;
  @override
  State<_MessageLinkDialog> createState() => _MessageLinkDialogState();
}

class _MessageLinkDialogState extends State<_MessageLinkDialog> {
  final _input = TextEditingController();
  bool _busy = false;
  String? _error;
  Future<void> _open() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    final route = ModalRoute.of(context);
    try {
      final opened = await openChatLink(
        context,
        widget.controller,
        _input.text,
        onOpenedHere: widget.onOpened,
      );
      if (opened && mounted && route?.isCurrent == true) {
        Navigator.pop(context);
      }
    } catch (error) {
      if (mounted) {
        setState(() {
          _error = error is ChatFailure
              ? error.message
              : 'Could not open this Matrix link.';
        });
      }
    } finally {
      // Covering this route can cancel navigation without throwing an error.
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => BloatDialog(
    title: const Text('Open a Matrix link'),
    content: SizedBox(
      width: 440,
      child: BloatTextField(
        controller: _input,
        autofocus: true,
        enabled: !_busy,
        label: 'Matrix link',
        placeholder: 'https://matrix.to/#/…',
        error: _error,
        onSubmitted: (_) => _open(),
      ),
    ),
    actions: [
      BloatTextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Cancel'),
      ),
      BloatButton(
        onPressed: _busy ? null : _open,
        child: Text(_busy ? 'Opening…' : 'Open link'),
      ),
    ],
  );
  @override
  void dispose() {
    _input.dispose();
    super.dispose();
  }
}
