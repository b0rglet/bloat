import 'dart:async';

import '../../app/glass_widgets.dart';
import '../../app/native_widgets.dart';
import '../../core/call_backend.dart';
import '../../core/call_coordinator.dart';
import '../../core/member_directory.dart';

/// One video, shown through a native texture: frames go from the call
/// straight to the texture and never through Dart.
class CallVideoView extends StatefulWidget {
  const CallVideoView({
    super.key,
    required this.textures,
    required this.show,
    this.mirror = false,
    this.previewActions,
  });

  final CallVideoTextures textures;

  /// Starts showing the video in the texture whose sink is at the address.
  final Stream<CallVideoSize> Function(int sinkAddress) show;

  /// Flips the video, as a self view should look like a mirror.
  final bool mirror;

  /// Preview controls stay usable for cancellation before the first frame.
  final Widget Function(bool ready)? previewActions;

  @override
  State<CallVideoView> createState() => _CallVideoViewState();
}

class _CallVideoViewState extends State<CallVideoView> {
  /// A video that ends while its tile still shows (a reconnect gave it a
  /// new track, or it was not being received yet) is asked for again after
  /// this long.
  static const _retry = Duration(seconds: 1);

  CallVideoTexture? _texture;
  StreamSubscription<CallVideoSize>? _sizes;
  Timer? _retryTimer;
  CallVideoSize? _size;
  bool? _previewRead;

  @override
  void initState() {
    super.initState();
    unawaited(_start());
  }

  Future<void> _start() async {
    final CallVideoTexture texture;
    try {
      texture = await widget.textures.create();
    } catch (_) {
      if (mounted && widget.previewActions != null) {
        setState(() => _previewRead = false);
      }
      return;
    }
    if (!mounted) {
      unawaited(texture.dispose());
      return;
    }
    _texture = texture;
    if (widget.previewActions != null) unawaited(_confirmPreview(texture));
    _show();
    setState(() {});
  }

  Future<void> _confirmPreview(CallVideoTexture texture) async {
    bool read;
    try {
      read = await texture.waitForFirstRead();
    } catch (_) {
      read = false;
    }
    if (mounted && identical(texture, _texture)) {
      setState(() => _previewRead = read);
    }
  }

  void _show() {
    final texture = _texture;
    if (texture == null || !mounted) return;
    _sizes = widget
        .show(texture.sinkAddress)
        .listen(
          (size) {
            if (mounted) setState(() => _size = size);
          },
          onError: (Object _) {},
          // Ended natively, so the call no longer holds the texture.
          onDone: () {
            _sizes = null;
            if (!mounted) return;
            if (widget.previewActions == null) {
              _retryTimer = Timer(_retry, _show);
              return;
            }
            // A new preview must earn its own first-frame confirmation.
            setState(() {
              _texture = null;
              _size = null;
              _previewRead = null;
            });
            unawaited(texture.dispose());
            _retryTimer = Timer(_retry, _start);
          },
        );
  }

  @override
  void dispose() {
    _retryTimer?.cancel();
    final sizes = _sizes, texture = _texture;
    _sizes = null;
    _texture = null;
    // The texture goes only once the call has let go of it.
    unawaited(() async {
      try {
        await sizes?.cancel();
      } finally {
        await texture?.dispose();
      }
    }());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final video = ExcludeSemantics(child: _video());
    final actions = widget.previewActions;
    if (actions == null) return video;
    final ready = _previewRead == true && _size != null;
    return Stack(
      fit: StackFit.expand,
      children: [
        video,
        if (!ready)
          Semantics(
            container: true,
            liveRegion: true,
            child: Center(
              child: ColoredBox(
                color: const Color(0xCC000000),
                child: Padding(
                  padding: const EdgeInsets.all(6),
                  child: Text(
                    _previewRead == false
                        ? 'Preview unavailable'
                        : 'Preparing preview…',
                    style: const TextStyle(
                      color: Color(0xFFFFFFFF),
                      fontSize: 12,
                    ),
                  ),
                ),
              ),
            ),
          ),
        Positioned(top: 6, right: 6, child: actions(ready)),
      ],
    );
  }

  Widget _video() {
    final texture = _texture, size = _size;
    if (texture == null || size == null) {
      return const ColoredBox(color: Color(0xFF000000));
    }
    Widget video = Texture(textureId: texture.textureId);
    if (size.rotation != 0) {
      video = RotatedBox(quarterTurns: size.rotation ~/ 90, child: video);
    }
    if (widget.mirror) {
      video = Transform.flip(flipX: true, child: video);
    }
    return ColoredBox(
      color: const Color(0xFF000000),
      child: Center(
        child: AspectRatio(aspectRatio: size.aspectRatio, child: video),
      ),
    );
  }
}

/// Above the conversation while its call has cameras on: a tile per camera,
/// this device's mirrored.
class CallStage extends StatelessWidget {
  const CallStage({
    super.key,
    required this.calls,
    required this.roomId,
    required this.textures,
    this.directory,
  });

  /// How tall the tiles are.
  static const height = 180.0;

  final CallCoordinator calls;
  final String roomId;
  final CallVideoTextures textures;
  final MemberDirectory? directory;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<ActiveCall?>(
    valueListenable: calls.active,
    builder: (context, active, _) {
      if (active == null || active.roomId != roomId || !textures.supported) {
        return const SizedBox.shrink();
      }
      final snapshot = active.snapshot;
      final cameras = [
        for (final participant in snapshot.participants)
          if (participant.connected && participant.camera) participant,
      ];
      final screens = [
        for (final participant in snapshot.participants)
          if (participant.connected && participant.screen) participant,
      ];
      final ownScreen = snapshot.screen;
      if (!snapshot.camera &&
          ownScreen == CallScreenShare.off &&
          cameras.isEmpty &&
          screens.isEmpty) {
        return const SizedBox.shrink();
      }
      final colors = BloatTheme.of(context).colors;
      return Container(
        key: const ValueKey('conversation-call-stage'),
        height: height,
        width: double.infinity,
        decoration: BoxDecoration(
          color: const Color(0xFF000000),
          border: Border(bottom: BorderSide(color: colors.border)),
        ),
        child: ListView(
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.all(6),
          children: [
            if (ownScreen != CallScreenShare.off)
              _Tile(
                key: const ValueKey('call-screen-self'),
                label: ownScreen == CallScreenShare.preview
                    ? 'Your screen, only you see this'
                    : 'Your screen',
                kind: 'screen',
                speaking: false,
                child: CallVideoView(
                  textures: textures,
                  show: calls.showOwnScreen,
                  previewActions: ownScreen == CallScreenShare.preview
                      ? (ready) => _PreviewActions(
                          calls: calls,
                          changing: active.changingScreen,
                          ready:
                              ready &&
                              snapshot.connection == CallConnection.connected,
                        )
                      : null,
                ),
              ),
            for (final participant in screens)
              _Tile(
                key: ValueKey(
                  'call-screen-${participant.userId}-${participant.deviceId}',
                ),
                label: participant.userId,
                kind: 'screen',
                user: participant.userId,
                roomId: roomId,
                directory: directory,
                speaking: false,
                child: CallVideoView(
                  textures: textures,
                  show: (sink) => calls.showVideo(
                    participant,
                    CallVideoSource.screen,
                    sink,
                  ),
                ),
              ),
            if (snapshot.camera)
              _Tile(
                key: const ValueKey('call-video-self'),
                label: 'You',
                speaking: snapshot.speaking,
                child: CallVideoView(
                  textures: textures,
                  show: calls.showOwnCamera,
                  mirror: true,
                ),
              ),
            for (final participant in cameras)
              _Tile(
                key: ValueKey(
                  'call-video-${participant.userId}-${participant.deviceId}',
                ),
                label: participant.userId,
                user: participant.userId,
                roomId: roomId,
                directory: directory,
                speaking: participant.speaking,
                child: CallVideoView(
                  textures: textures,
                  show: (sink) => calls.showVideo(
                    participant,
                    CallVideoSource.camera,
                    sink,
                  ),
                ),
              ),
          ],
        ),
      );
    },
  );
}

class _Tile extends StatelessWidget {
  const _Tile({
    super.key,
    required this.label,
    required this.speaking,
    required this.child,
    this.kind = 'camera',
    this.user,
    this.roomId,
    this.directory,
  });

  final String label;

  /// What the tile shows, as read out: camera or screen.
  final String kind;
  final String? user, roomId;
  final MemberDirectory? directory;
  final bool speaking;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final user = this.user, roomId = this.roomId, source = directory;
    Widget tile(String name) => Semantics(
      label: speaking ? '$name, $kind, speaking' : '$name, $kind',
      child: Padding(
        padding: const EdgeInsets.only(right: 6),
        child: AspectRatio(
          aspectRatio: 16 / 9,
          child: DecoratedBox(
            position: DecorationPosition.foreground,
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(6),
              border: Border.all(
                width: 2,
                color: speaking
                    ? CupertinoColors.systemGreen
                    : const Color(0x00000000),
              ),
            ),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(6),
              child: Stack(
                fit: StackFit.expand,
                children: [
                  child,
                  Positioned(
                    left: 6,
                    bottom: 6,
                    child: ExcludeSemantics(
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          color: const Color(0x99000000),
                          borderRadius: BorderRadius.circular(4),
                        ),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 2,
                          ),
                          child: ConstrainedBox(
                            constraints: const BoxConstraints(maxWidth: 200),
                            child: Text(
                              name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontSize: 11,
                                color: Color(0xFFFFFFFF),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );

    if (user == null || roomId == null || source == null) return tile(label);
    return FutureBuilder<MemberProfile>(
      key: ValueKey((source, roomId, user)),
      future: source.profile(roomId, user),
      builder: (_, snapshot) =>
          tile(snapshot.data?.displayNameFor(user) ?? label),
    );
  }
}

/// Over a previewed screen: send it to the call, or stop.
class _PreviewActions extends StatelessWidget {
  const _PreviewActions({
    required this.calls,
    required this.changing,
    required this.ready,
  });

  final CallCoordinator calls;
  final bool changing;
  final bool ready;

  @override
  Widget build(BuildContext context) => DecoratedBox(
    decoration: BoxDecoration(
      color: BloatTheme.of(context).colors.surface,
      border: Border.all(color: BloatTheme.of(context).colors.border),
      borderRadius: BorderRadius.circular(6),
    ),
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        BloatTextButton(
          key: const ValueKey('call-screen-share'),
          onPressed: changing || !ready
              ? null
              : () => unawaited(calls.shareScreen()),
          child: const Text('Share'),
        ),
        BloatTextButton(
          key: const ValueKey('call-screen-cancel'),
          onPressed: changing ? null : () => unawaited(calls.stopScreen()),
          child: const Text('Cancel'),
        ),
      ],
    ),
  );
}
