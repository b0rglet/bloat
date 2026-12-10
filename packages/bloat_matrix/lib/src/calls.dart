part of 'client.dart';

/// Where a joined call is.
enum CallPhase { connecting, connected, reconnecting, ended }

/// This device's screen sharing: [preview] is captured and shown only here.
enum ScreenShare { off, preview, sharing }

/// Another device in a joined call.
class CallMember {
  const CallMember({
    required this.userId,
    required this.deviceId,
    required this.bloat,
    required this.connected,
    required this.speaking,
    required this.microphone,
    required this.camera,
    required this.screen,
  });

  final String userId;
  final String deviceId;

  /// The device runs Bloat.
  final bool bloat;

  /// Connected to the call's media, not only a member of the call.
  final bool connected;
  final bool speaking;

  /// Sends unmuted microphone audio.
  final bool microphone;

  /// Sends camera video this device receives.
  final bool camera;

  /// Shares a screen this device receives.
  final bool screen;
}

/// Everything shown about a joined call.
class CallState {
  const CallState({
    required this.phase,
    required this.microphone,
    required this.camera,
    required this.screen,
    required this.speaking,
    required this.members,
    this.notice,
    required this.endedReason,
  });

  final CallPhase phase;

  /// This device's microphone is on.
  final bool microphone;

  /// This device's camera is on.
  final bool camera;

  /// Where this device's screen sharing is.
  final ScreenShare screen;

  /// This device is speaking.
  final bool speaking;

  /// The other devices in the call, oldest membership first.
  final List<CallMember> members;

  /// Something to tell the user that did not end the call, such as the
  /// camera stopping on its own.
  final String? notice;

  /// Why the call ended without being left.
  final String? endedReason;
}

CallState readCallState(WireReader r) {
  final phase = r.u32();
  if (phase >= CallPhase.values.length) {
    throw const FormatException('Unknown call phase.');
  }
  final microphone = r.boolean(), camera = r.boolean();
  final screen = r.u32();
  if (screen >= ScreenShare.values.length) {
    throw const FormatException('Unknown screen sharing state.');
  }
  return CallState(
    phase: CallPhase.values[phase],
    microphone: microphone,
    camera: camera,
    screen: ScreenShare.values[screen],
    speaking: r.boolean(),
    members: r.list(
      () => CallMember(
        userId: r.string(),
        deviceId: r.string(),
        bloat: r.boolean(),
        connected: r.boolean(),
        speaking: r.boolean(),
        microphone: r.boolean(),
        camera: r.boolean(),
        screen: r.boolean(),
      ),
    ),
    notice: r.optional(r.string),
    endedReason: r.optional(r.string),
  );
}

/// Which of a device's videos a view shows.
enum VideoSource { camera, screen }

/// The size of the frames a video view receives, and the clockwise rotation
/// in degrees (0, 90, 180 or 270) that shows them upright.
class VideoSize {
  const VideoSize(this.width, this.height, this.rotation);
  final int width;
  final int height;
  final int rotation;

  /// Width over height as shown, after the rotation.
  double get aspectRatio => width == 0 || height == 0
      ? 16 / 9
      : rotation % 180 == 0
      ? width / height
      : height / width;
}

VideoSize readVideoSize(WireReader r) => VideoSize(r.u32(), r.u32(), r.u32());

/// This device's membership in one room's call, with its microphone,
/// speakers and camera. [leave] or [dispose] ends it; disposing its session does too.
class MatrixCall extends NativeHandle {
  MatrixCall._(super.id, this._parent);
  ChatSession? _parent;
  WeakReference<MatrixCall>? _registration;

  /// The call's state now and as it changes; it ends after phase
  /// [CallPhase.ended].
  Stream<CallState> watch() => isReleased(this)
      ? Stream.error(released)
      : NativeTransport.instance.watch(
          231,
          handleId(this),
          null,
          readCallState,
          owner: this,
        );

  /// Turns the microphone on or off. Off stops capture, not only sending.
  Future<void> setMicrophone(bool on) => isReleased(this)
      ? Future.error(released)
      : NativeTransport.instance.call(
          232,
          handleId(this),
          WireWriter()..boolean(on),
          (_) {},
          owner: this,
        );

  /// Turns the camera on or off. On asks for camera access the first time;
  /// off stops capture, so the camera light goes out.
  Future<void> setCamera(bool on) => isReleased(this)
      ? Future.error(released)
      : NativeTransport.instance.call(
          235,
          handleId(this),
          WireWriter()..boolean(on),
          (_) {},
          owner: this,
        );

  /// Shows the system's picker, then captures what the user picked and
  /// shows it only on this device until [shareScreen]. False when the user
  /// cancelled. Picking again replaces what is captured.
  Future<bool> previewScreen() => _screen(1, (r) => r.boolean());

  /// Sends the previewed screen to the call.
  Future<void> shareScreen() => _screen(2, (_) {});

  /// Stops sharing or previewing the screen, and stops capture.
  Future<void> stopScreen() => _screen(0, (_) {});

  Future<T> _screen<T>(int action, T Function(WireReader) read) =>
      isReleased(this)
      ? Future.error(released)
      : NativeTransport.instance.call(
          237,
          handleId(this),
          WireWriter()..u32(action),
          read,
          owner: this,
        );

  /// Shows a device's [source] video, or this device's own camera, in the
  /// texture whose sink block is at [sinkAddress] (see desktop_services'
  /// `DesktopVideoTexture`). Streams each new frame size, and ends when the
  /// video ends or the call does; cancelling stops it. Nothing reaches the
  /// sink after the stream ends, so the texture may then be disposed. A
  /// video that is not being received ends at once.
  Stream<VideoSize> showVideo({
    required String userId,
    required String deviceId,
    required VideoSource source,
    required int sinkAddress,
  }) => isReleased(this)
      ? Stream.error(released)
      : NativeTransport.instance.watch(
          236,
          handleId(this),
          WireWriter()
            ..string(userId)
            ..string(deviceId)
            ..u32(source.index)
            ..u64(sinkAddress),
          readVideoSize,
          owner: this,
        );

  /// Leaves the call and waits until this device's membership has ended.
  Future<void> leave() => isReleased(this)
      ? Future.error(released)
      : NativeTransport.instance.call(
          233,
          handleId(this),
          null,
          (_) {},
          owner: this,
        );

  @override
  void dispose() {
    _parent?._calls.remove(_registration);
    _parent = null;
    _registration = null;
    super.dispose();
  }
}
