import 'dart:async';

import '../../app/glass_widgets.dart';
import '../../app/native_widgets.dart';
import '../../core/models.dart';
import '../../core/room_features_backend.dart';

Future<void> showMemberSafety(
  BuildContext context, {
  required RoomAdministrationBackend backend,
  required String roomId,
  required String userId,
  VoidCallback? onIgnoreChanged,
}) => showBloatDialog<void>(
  context: context,
  builder: (_) => MemberSafetyDialog(
    backend: backend,
    roomId: roomId,
    userId: userId,
    onIgnoreChanged: onIgnoreChanged,
  ),
);

Future<void> showReportMessage(
  BuildContext context, {
  required RoomAdministrationBackend backend,
  required String roomId,
  required String eventId,
}) => showBloatDialog<void>(
  context: context,
  builder: (_) =>
      ReportMessageDialog(backend: backend, roomId: roomId, eventId: eventId),
);

Future<void> showIgnoredUsers(
  BuildContext context,
  RoomAdministrationBackend backend,
) => showBloatDialog<void>(
  context: context,
  builder: (_) => IgnoredUsersDialog(backend: backend),
);

String _failure(Object error, String fallback) =>
    error is ChatFailure ? error.message : fallback;

String _membershipLabel(String membership) => switch (membership) {
  'join' => 'Joined',
  'invite' => 'Invited',
  'knock' => 'Requested to join',
  'leave' => 'Not in the room',
  'ban' => 'Banned',
  _ => 'Membership unavailable',
};

String _roleLabel(String powerLevel) => switch (powerLevel) {
  'creator' => 'Room creator',
  '0' => 'Member',
  '50' => 'Moderator',
  '100' => 'Administrator',
  _ => 'Custom role (power level $powerLevel)',
};

class MemberSafetyDialog extends StatefulWidget {
  const MemberSafetyDialog({
    super.key,
    required this.backend,
    required this.roomId,
    required this.userId,
    this.onIgnoreChanged,
  });
  final VoidCallback? onIgnoreChanged;
  final RoomAdministrationBackend backend;
  final String roomId, userId;
  @override
  State<MemberSafetyDialog> createState() => _MemberSafetyDialogState();
}

class _MemberSafetyDialogState extends State<MemberSafetyDialog> {
  RoomMemberActions? _actions;
  String? _error, _notice;
  bool _loading = true, _busy = false;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final value = await widget.backend.memberActions(
        widget.roomId,
        widget.userId,
      );
      if (mounted) setState(() => _actions = value);
    } catch (error) {
      if (mounted) {
        setState(() {
          _actions = null;
          _error = _failure(error, 'Could not load member actions. Try again.');
        });
      }
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _run(Future<void> Function() action, String notice) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
      _notice = null;
    });
    try {
      await action();
      if (!mounted) return;
      setState(() => _notice = notice);
      await _load();
    } catch (error) {
      if (mounted) {
        setState(
          () => _error = _failure(
            error,
            'Could not apply this change. Try again.',
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _moderate(RoomMemberAction action, {int powerLevel = 0}) async {
    final label = switch (action) {
      RoomMemberAction.kick => 'Remove from room',
      RoomMemberAction.ban => 'Ban from room',
      RoomMemberAction.unban => 'Remove ban',
      RoomMemberAction.role =>
        'Make ${_roleLabel('$powerLevel').toLowerCase()}',
    };
    final detail = switch (action) {
      RoomMemberAction.kick => 'Removes this person from the room. They can join again if the room allows it.',
      RoomMemberAction.ban => 'Removes this person and prevents them from rejoining until their ban is removed.',
      RoomMemberAction.unban => 'Allows this person to join again if the room allows it. This does not send an invitation.',
      RoomMemberAction.role when powerLevel == 100 => 'Administrators can change room settings and manage other members. You may not be able to undo this promotion yourself.',
      RoomMemberAction.role when powerLevel == 50 => 'Moderators can manage members and messages when the room permissions allow it.',
      RoomMemberAction.role => 'Removes this person’s elevated permissions. Their access will follow the room’s rules for members.',
    };
    final explanation = await showBloatDialog<String>(
      context: context,
      builder: (_) => _ModerationConfirmation(
        label: label,
        detail: detail,
        userId: widget.userId,
        role: action == RoomMemberAction.role,
      ),
    );
    if (explanation == null || !mounted) return;
    await _run(
      () => widget.backend.moderateMember(
        widget.roomId,
        widget.userId,
        action,
        reason: explanation,
        powerLevel: powerLevel,
      ),
      'Room member updated. Membership changes may take a moment to sync.',
    );
  }

  @override
  Widget build(BuildContext context) {
    final value = _actions;
    return BloatDialog(
      title: const Text('Member actions'),
      scrollable: true,
      content: SizedBox(
        width: 430,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            BloatSelectableText(widget.userId),
            const SizedBox(height: 12),
            if (_loading || _busy) const BloatProgress(),
            if (_error != null)
              Semantics(
                liveRegion: true,
                child: Text(
                  _error!,
                  style: TextStyle(color: BloatTheme.of(context).colors.error),
                ),
              ),
            if (_notice != null)
              Semantics(liveRegion: true, child: Text(_notice!)),
            if (value != null) ...[
              Text(
                '${_membershipLabel(value.membership)} · ${_roleLabel(value.powerLevel)}',
                style: BloatTheme.of(context).text.small,
              ),
              const SizedBox(height: 12),
              if (!value.own) ...[
                const Text(
                  'Ignoring hides this person’s messages for your account after sync. It does not remove them from the room.',
                ),
                BloatTextButton(
                  key: const ValueKey('toggle-ignore-user'),
                  onPressed: _busy || _loading
                      ? null
                      : () => _run(
                          () async {
                            final invalidate = widget.onIgnoreChanged;
                            await widget.backend.setUserIgnored(
                              widget.userId,
                              !value.ignored,
                            );
                            invalidate?.call();
                          },
                          value.ignored
                              ? 'User is no longer ignored.'
                              : 'User ignored.',
                        ),
                  child: Text(
                    value.ignored ? 'Stop ignoring user' : 'Ignore user',
                  ),
                ),
              ],
              if (value.canKick ||
                  value.canBan ||
                  value.canUnban ||
                  value.canSetPower) ...[
                const BloatDivider(),
                const Text('Room moderation'),
                Wrap(
                  spacing: 8,
                  children: [
                    if (value.canKick)
                      BloatTextButton(
                        onPressed: _busy || _loading
                            ? null
                            : () => _moderate(RoomMemberAction.kick),
                        child: const Text('Remove from room…'),
                      ),
                    if (value.canBan)
                      BloatTextButton(
                        onPressed: _busy || _loading
                            ? null
                            : () => _moderate(RoomMemberAction.ban),
                        child: const Text('Ban…'),
                      ),
                    if (value.canUnban)
                      BloatTextButton(
                        onPressed: _busy || _loading
                            ? null
                            : () => _moderate(RoomMemberAction.unban),
                        child: const Text('Remove ban…'),
                      ),
                    if (value.canSetPower)
                      BloatMenuButton<int>(
                        tooltip: 'Change member role',
                        enabled: !_busy && !_loading,
                        child: const Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text('Change role…'),
                            SizedBox(width: 6),
                            Icon(CupertinoIcons.chevron_down, size: 12),
                          ],
                        ),
                        onSelected: (level) =>
                            _moderate(RoomMemberAction.role, powerLevel: level),
                        itemBuilder: (_) => [
                          for (final (level, label) in const [
                            (0, 'Member (0)'),
                            (50, 'Moderator (50)'),
                            (100, 'Administrator (100)'),
                          ])
                            BloatMenuItem(
                              value: level,
                              enabled:
                                  value.canGrant(level) &&
                                  value.powerLevel != '$level',
                              child: Text(label),
                            ),
                        ],
                      ),
                  ],
                ),
              ],
            ],
          ],
        ),
      ),
      actions: [
        BloatTextButton(
          onPressed: _busy || _loading ? null : _load,
          child: Text(_error == null ? 'Refresh' : 'Retry'),
        ),
        BloatTextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Done'),
        ),
      ],
    );
  }
}

class _ModerationConfirmation extends StatefulWidget {
  const _ModerationConfirmation({
    required this.label,
    required this.detail,
    required this.userId,
    required this.role,
  });
  final String label, detail, userId;
  final bool role;
  @override
  State<_ModerationConfirmation> createState() =>
      _ModerationConfirmationState();
}

class _ModerationConfirmationState extends State<_ModerationConfirmation> {
  final _reason = TextEditingController();
  @override
  void dispose() {
    _reason.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => BloatDialog(
    title: Text('${widget.label}?'),
    scrollable: true,
    content: SizedBox(
      width: 400,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(widget.userId),
          const SizedBox(height: 12),
          Text(widget.detail),
          if (!widget.role) ...[
            const SizedBox(height: 12),
            BloatTextField(
              controller: _reason,
              label: 'Reason (optional)',
              maxLines: 3,
            ),
          ],
        ],
      ),
    ),
    actions: [
      BloatTextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Cancel'),
      ),
      BloatButton(
        onPressed: () => Navigator.pop(context, _reason.text),
        child: Text(widget.label),
      ),
    ],
  );
}

class ReportMessageDialog extends StatefulWidget {
  const ReportMessageDialog({
    super.key,
    required this.backend,
    required this.roomId,
    required this.eventId,
  });
  final RoomAdministrationBackend backend;
  final String roomId, eventId;
  @override
  State<ReportMessageDialog> createState() => _ReportMessageDialogState();
}

class _ReportMessageDialogState extends State<ReportMessageDialog> {
  final _reason = TextEditingController();
  String? _error;
  bool _busy = false, _sent = false;
  @override
  void dispose() {
    _reason.dispose();
    super.dispose();
  }

  Future<void> _send() async {
    if (_busy || _sent) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.backend.reportMessage(
        widget.roomId,
        widget.eventId,
        _reason.text,
      );
      if (mounted) setState(() => _sent = true);
    } catch (error) {
      if (mounted) {
        setState(
          () => _error = _failure(
            error,
            'Could not send the report. Your reason has been kept.',
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => BloatDialog(
    title: Text(_sent ? 'Report sent' : 'Report message'),
    scrollable: true,
    content: SizedBox(
      width: 420,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            _sent ? 'Your homeserver administrator has received the report.' : 'This sends the message ID and your reason to your homeserver administrator. It does not remove the message.',
          ),
          if (!_sent) ...[
            const SizedBox(height: 12),
            BloatTextField(
              key: const ValueKey('report-reason'),
              controller: _reason,
              label: 'Reason (optional)',
              maxLines: 4,
              enabled: !_busy,
            ),
          ],
          if (_busy) const BloatProgress(),
          if (_error != null)
            Semantics(
              liveRegion: true,
              child: Text(
                _error!,
                style: TextStyle(color: BloatTheme.of(context).colors.error),
              ),
            ),
        ],
      ),
    ),
    actions: [
      BloatTextButton(
        onPressed: () => Navigator.pop(context),
        child: Text(_sent ? 'Done' : 'Cancel'),
      ),
      if (!_sent)
        BloatButton(
          onPressed: _busy ? null : _send,
          child: const Text('Send report'),
        ),
    ],
  );
}

class IgnoredUsersDialog extends StatefulWidget {
  const IgnoredUsersDialog({super.key, required this.backend});
  final RoomAdministrationBackend backend;
  @override
  State<IgnoredUsersDialog> createState() => _IgnoredUsersDialogState();
}

class _IgnoredUsersDialogState extends State<IgnoredUsersDialog> {
  List<String> _users = const [];
  String? _error;
  bool _busy = true;
  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final users = await widget.backend.ignoredUsers();
      if (mounted) setState(() => _users = users);
    } catch (error) {
      if (mounted) {
        setState(
          () => _error = _failure(
            error,
            'Could not load ignored users. Try again.',
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _unignore(String user) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.backend.setUserIgnored(user, false);
      if (mounted) {
        setState(
          () => _users = _users.where((value) => value != user).toList(),
        );
      }
    } catch (error) {
      if (mounted) {
        setState(
          () => _error = _failure(
            error,
            'Could not stop ignoring this user. Try again.',
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => BloatDialog(
    title: const Text('Ignored users'),
    content: SizedBox(
      width: 470,
      height: 280,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (_busy) const BloatProgress(),
          Expanded(
            child: CustomScrollView(
              key: ValueKey(_error),
              slivers: [
                if (_error != null)
                  SliverToBoxAdapter(
                    child: Semantics(
                      liveRegion: true,
                      child: Text(
                        _error!,
                        style: TextStyle(
                          color: BloatTheme.of(context).colors.error,
                        ),
                      ),
                    ),
                  ),
                if (!_busy && _error == null && _users.isEmpty)
                  const SliverToBoxAdapter(
                    child: Text('No users are ignored by this account.'),
                  ),
                SliverList.builder(
                  itemCount: _users.length,
                  itemBuilder: (context, index) => Padding(
                    padding: const EdgeInsets.symmetric(vertical: 6),
                    child: Row(
                      children: [
                        Expanded(child: BloatSelectableText(_users[index])),
                        const SizedBox(width: 8),
                        BloatTextButton(
                          onPressed: _busy
                              ? null
                              : () => _unignore(_users[index]),
                          child: const Text('Stop ignoring'),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    ),
    actions: [
      BloatTextButton(
        onPressed: _busy ? null : _load,
        child: const Text('Refresh'),
      ),
      BloatTextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Done'),
      ),
    ],
  );
}
