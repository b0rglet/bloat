import 'dart:async';

import '../../app/glass_widgets.dart';
import '../../app/mobile_side_navigation.dart';
import '../../app/native_widgets.dart';
import '../../app/symbols.dart';
import '../../core/call_backend.dart';
import '../../core/call_coordinator.dart';
import '../../core/member_directory.dart';
import '../../platform/mobile_platform.dart';
import '../timeline/member_avatars.dart';

/// Joins or leaves a room's call from the conversation toolbar.
class CallButton extends StatelessWidget {
  const CallButton({super.key, required this.calls, required this.roomId});

  final CallCoordinator calls;
  final String roomId;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<ActiveCall?>(
    valueListenable: calls.active,
    builder: (context, active, _) {
      final here = active?.roomId == roomId;
      return BloatIconButton(
        key: const ValueKey('conversation-call'),
        tooltip: here ? 'Leave call' : 'Join call',
        onPressed: () => unawaited(here ? calls.leave() : calls.join(roomId)),
        icon: BloatSymbolIcon(
          here ? BloatSymbol.leaveCall : BloatSymbol.call,
          size: 16,
          color: here ? BloatTheme.of(context).colors.error : null,
        ),
      );
    },
  );
}

/// Joins or leaves a room's call from the mobile conversation header.
class MobileCallButton extends StatelessWidget {
  const MobileCallButton({
    super.key,
    required this.calls,
    required this.roomId,
  });

  final CallCoordinator calls;
  final String roomId;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<ActiveCall?>(
    valueListenable: calls.active,
    builder: (context, active, _) {
      final here = active?.roomId == roomId;
      return MobileToolbarButton(
        key: const ValueKey('mobile-conversation-call'),
        icon: here ? CupertinoIcons.phone_down_fill : CupertinoIcons.phone,
        label: here ? 'Leave call' : 'Join call',
        onPressed: () => unawaited(here ? calls.leave() : calls.join(roomId)),
      );
    },
  );
}

/// Under the conversation header: this room's call, joined or not. Shows
/// nothing when no one is in it.
class CallBar extends StatefulWidget {
  const CallBar({
    super.key,
    required this.calls,
    required this.roomId,
    this.joinable = true,
    this.directory,
  });

  final CallCoordinator calls;
  final String roomId;

  /// This device could join the room's call (calls need an encrypted room).
  final bool joinable;
  final MemberDirectory? directory;

  @override
  State<CallBar> createState() => _CallBarState();
}

class _CallBarState extends State<CallBar> {
  /// After a failure, who is in the call is looked up again this much later.
  static const _retry = Duration(seconds: 5);

  StreamSubscription<List<String>>? _subscription;
  Timer? _retryTimer;
  List<String> _inCall = const [];

  @override
  void initState() {
    super.initState();
    _watch();
  }

  @override
  void didUpdateWidget(CallBar old) {
    super.didUpdateWidget(old);
    if (old.roomId != widget.roomId || old.calls != widget.calls) _watch();
  }

  void _watch() {
    _retryTimer?.cancel();
    unawaited(_subscription?.cancel());
    _inCall = const [];
    _subscription = widget.calls
        .watchRoom(widget.roomId)
        .listen(
          (users) {
            if (mounted) setState(() => _inCall = users);
          },
          onError: (Object _) {
            // Who is in the call is optional context: show nothing for now
            // and look again.
            if (!mounted) return;
            setState(() => _inCall = const []);
            _retryTimer = Timer(_retry, () {
              if (mounted) setState(_watch);
            });
          },
        );
  }

  @override
  void dispose() {
    _retryTimer?.cancel();
    unawaited(_subscription?.cancel());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final calls = widget.calls;
    return ValueListenableBuilder<CallFailure?>(
      valueListenable: calls.failure,
      builder: (context, failure, _) => ValueListenableBuilder<ActiveCall?>(
        valueListenable: calls.active,
        builder: (context, active, _) {
          final children = <Widget>[
            if (active?.roomId == widget.roomId)
              _JoinedCall(
                calls: calls,
                call: active!,
                roomId: widget.roomId,
                directory: widget.directory,
              )
            else if (_inCall.isNotEmpty)
              _OthersInCall(
                calls: calls,
                roomId: widget.roomId,
                users: _inCall,
                joinable: widget.joinable,
              ),
            if (failure != null && failure.roomId == widget.roomId)
              _Failure(calls: calls, message: failure.message),
          ];
          if (children.isEmpty) return const SizedBox.shrink();
          final colors = BloatTheme.of(context).colors;
          return Container(
            key: const ValueKey('conversation-call-bar'),
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
            decoration: BoxDecoration(
              color: colors.mutedSurface,
              border: Border(bottom: BorderSide(color: colors.border)),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: children,
            ),
          );
        },
      ),
    );
  }
}

class _OthersInCall extends StatelessWidget {
  const _OthersInCall({
    required this.calls,
    required this.roomId,
    required this.users,
    required this.joinable,
  });

  final CallCoordinator calls;
  final String roomId;
  final List<String> users;
  final bool joinable;

  @override
  Widget build(BuildContext context) {
    final count = users.length;
    return Row(
      children: [
        Icon(
          CupertinoIcons.waveform,
          size: 14,
          color: BloatTheme.of(context).colors.secondaryText,
        ),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            count == 1 ? '1 person in the call' : '$count people in the call',
            style: const TextStyle(fontSize: 12),
          ),
        ),
        if (calls.canJoin && joinable)
          BloatTextButton(
            key: const ValueKey('conversation-call-join'),
            onPressed: () => unawaited(calls.join(roomId)),
            child: const Text('Join'),
          ),
      ],
    );
  }
}

/// Keeps capture controls in reach when the call's room is out of view.
class BackgroundCallBar extends StatelessWidget {
  const BackgroundCallBar({
    super.key,
    required this.calls,
    required this.call,
    required this.label,
    required this.onReturn,
  });

  final CallCoordinator calls;
  final ActiveCall call;
  final String label;
  final VoidCallback? onReturn;

  @override
  Widget build(BuildContext context) {
    final colors = BloatTheme.of(context).colors;
    final status = switch (call.snapshot.connection) {
      CallConnection.connecting => 'Joining',
      CallConnection.reconnecting => 'Reconnecting',
      _ when call.snapshot.screen == CallScreenShare.sharing =>
        'Sharing screen',
      _ when call.snapshot.screen == CallScreenShare.preview =>
        'Screen preview',
      _ when call.snapshot.camera => 'Camera on',
      _ => 'In call',
    };
    return Container(
      decoration: BoxDecoration(
        color: colors.mutedSurface,
        border: Border(bottom: BorderSide(color: colors.border)),
      ),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          _JoinedCall(
            calls: calls,
            call: call,
            roomId: call.roomId,
            directory: null,
            heading: Align(
              alignment: Alignment.centerLeft,
              child: GlassTooltip(
                message: 'Return to $label',
                child: BloatTextButton.icon(
                  key: const ValueKey('return-to-call'),
                  onPressed: onReturn,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 4,
                  ),
                  icon: const Icon(CupertinoIcons.waveform, size: 15),
                  label: Text(
                    '$status · $label',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 12),
                  ),
                ),
              ),
            ),
          ),
          ValueListenableBuilder<CallFailure?>(
            valueListenable: calls.failure,
            builder: (_, failure, _) =>
                failure != null && failure.roomId == call.roomId
                ? _Failure(calls: calls, message: failure.message)
                : const SizedBox.shrink(),
          ),
        ],
      ),
    );
  }
}

class _JoinedCall extends StatelessWidget {
  const _JoinedCall({
    required this.calls,
    required this.call,
    required this.roomId,
    required this.directory,
    this.heading,
  });

  final CallCoordinator calls;
  final ActiveCall call;
  final Widget? heading;
  final String roomId;
  final MemberDirectory? directory;

  @override
  Widget build(BuildContext context) {
    final colors = BloatTheme.of(context).colors;
    final snapshot = call.snapshot;
    final status = switch (snapshot.connection) {
      CallConnection.connecting => 'Joining the call…',
      CallConnection.reconnecting => 'Reconnecting…',
      CallConnection.connected || CallConnection.ended => null,
    };
    final microphone = snapshot.microphone;
    final camera = snapshot.camera;
    final connecting = snapshot.connection == CallConnection.connecting;
    // Starting a new publication waits for the connection. Stopping capture
    // stays available while the native driver handles republished tracks.
    final settled = snapshot.connection == CallConnection.connected;
    // iOS can receive video but cannot publish a camera or screen yet.
    final offerVideo = heading == null && !mobilePlatform;
    return Row(
      children: [
        Expanded(
          child:
              heading ??
              (status != null
                  ? Text(
                      status,
                      style: TextStyle(
                        fontSize: 12,
                        color: colors.secondaryText,
                      ),
                    )
                  : SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: Row(
                        children: [
                          _Participant(
                            key: const ValueKey('call-participant-self'),
                            user: null,
                            roomId: roomId,
                            directory: directory,
                            speaking: snapshot.speaking,
                            microphone: microphone,
                            connected: true,
                          ),
                          for (final participant in snapshot.participants)
                            _Participant(
                              key: ValueKey(
                                'call-participant-${participant.userId}-${participant.deviceId}',
                              ),
                              user: participant.userId,
                              roomId: roomId,
                              directory: directory,
                              speaking: participant.speaking,
                              microphone: participant.microphone,
                              connected: participant.connected,
                            ),
                        ],
                      ),
                    )),
        ),
        if (offerVideo || snapshot.screen != CallScreenShare.off)
          BloatIconButton(
            key: const ValueKey('conversation-call-screen'),
            tooltip: switch (snapshot.screen) {
              CallScreenShare.off => 'Share screen',
              CallScreenShare.preview => 'Cancel screen sharing',
              CallScreenShare.sharing => 'Stop sharing screen',
            },
            onPressed:
                call.changingScreen ||
                    (!settled && snapshot.screen == CallScreenShare.off)
                ? null
                : () => unawaited(
                    snapshot.screen == CallScreenShare.off
                        ? calls.previewScreen()
                        : calls.stopScreen(),
                  ),
            icon: BloatSymbolIcon(
              snapshot.screen == CallScreenShare.off
                  ? BloatSymbol.shareScreen
                  : BloatSymbol.stopSharingScreen,
              size: 15,
              color: snapshot.screen == CallScreenShare.sharing
                  ? colors.error
                  : null,
            ),
          ),
        if (offerVideo || camera)
          BloatIconButton(
            key: const ValueKey('conversation-call-camera'),
            tooltip: camera ? 'Turn off camera' : 'Turn on camera',
            onPressed: call.changingCamera || (!settled && !camera)
                ? null
                : () => unawaited(calls.setCamera(!camera)),
            icon: BloatSymbolIcon(
              camera ? BloatSymbol.camera : BloatSymbol.cameraOff,
              size: 15,
            ),
          ),
        BloatIconButton(
          key: const ValueKey('conversation-call-microphone'),
          tooltip: microphone ? 'Turn off microphone' : 'Turn on microphone',
          onPressed: call.changingMicrophone || connecting
              ? null
              : () => unawaited(calls.setMicrophone(!microphone)),
          icon: BloatSymbolIcon(
            microphone ? BloatSymbol.microphone : BloatSymbol.microphoneOff,
            size: 15,
            color: microphone ? null : colors.error,
          ),
        ),
        BloatIconButton(
          key: const ValueKey('conversation-call-leave'),
          tooltip: 'Leave call',
          onPressed: () => unawaited(calls.leave()),
          icon: BloatSymbolIcon(
            BloatSymbol.leaveCall,
            size: 15,
            color: colors.error,
          ),
        ),
      ],
    );
  }
}

/// One device in the call: avatar with a ring while speaking, and a crossed
/// microphone while muted. [user] null is this device.
class _Participant extends StatelessWidget {
  const _Participant({
    super.key,
    required this.user,
    required this.roomId,
    required this.directory,
    required this.speaking,
    required this.microphone,
    required this.connected,
  });

  final String? user;
  final String roomId;
  final MemberDirectory? directory;
  final bool speaking, microphone, connected;

  @override
  Widget build(BuildContext context) {
    final colors = BloatTheme.of(context).colors;
    final user = this.user;
    final source = directory;
    Widget chip(MemberProfile? profile) {
      final name = user == null ? 'You' : profile?.displayNameFor(user) ?? user;
      final state = [
        if (!connected) 'connecting',
        if (speaking) 'speaking',
        if (!microphone) 'microphone off',
      ];
      return Semantics(
        label: state.isEmpty ? name : '$name, ${state.join(', ')}',
        child: ExcludeSemantics(
          child: Opacity(
            opacity: connected ? 1 : .5,
            child: Padding(
              padding: const EdgeInsets.only(right: 12),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  DecoratedBox(
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      border: Border.all(
                        width: 2,
                        color: speaking
                            ? CupertinoColors.systemGreen
                            : const Color(0x00000000),
                      ),
                    ),
                    child: Padding(
                      padding: const EdgeInsets.all(1),
                      child: MemberAvatar(
                        user: user ?? 'you',
                        name: name,
                        room: user == null ? null : roomId,
                        avatar: profile?.avatarKey,
                        directory: user == null ? null : source,
                        size: 20,
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 140),
                    child: Text(
                      name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 12),
                    ),
                  ),
                  if (!microphone) ...[
                    const SizedBox(width: 4),
                    BloatSymbolIcon(
                      BloatSymbol.microphoneOff,
                      size: 11,
                      color: colors.secondaryText,
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      );
    }

    if (user == null || source == null) return chip(null);
    return FutureBuilder<MemberProfile>(
      key: ValueKey((source, roomId, user)),
      future: source.profile(roomId, user),
      builder: (_, snapshot) => chip(snapshot.data),
    );
  }
}

class _Failure extends StatelessWidget {
  const _Failure({required this.calls, required this.message});

  final CallCoordinator calls;
  final String message;

  @override
  Widget build(BuildContext context) => Row(
    children: [
      Expanded(
        child: Semantics(
          liveRegion: true,
          child: Text(
            message,
            style: TextStyle(
              fontSize: 12,
              color: BloatTheme.of(context).colors.error,
            ),
          ),
        ),
      ),
      BloatIconButton(
        tooltip: 'Dismiss',
        onPressed: calls.dismissFailure,
        icon: const BloatSymbolIcon(BloatSymbol.close, size: 12),
      ),
    ],
  );
}
