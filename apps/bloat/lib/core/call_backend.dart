/// Room calls as the app sees them, without Matrix SDK objects.
library;

enum CallConnection { connecting, connected, reconnecting, ended }

/// This device's screen sharing: [preview] is captured and shown only here.
enum CallScreenShare { off, preview, sharing }

/// Another device in a joined call.
class CallParticipantView {
  const CallParticipantView({
    required this.userId,
    required this.deviceId,
    required this.connected,
    required this.speaking,
    required this.microphone,
    this.camera = false,
    this.screen = false,
  });

  final String userId;
  final String deviceId;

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

/// A joined call's state.
class CallSnapshot {
  const CallSnapshot({
    required this.connection,
    required this.microphone,
    required this.speaking,
    required this.participants,
    this.camera = false,
    this.screen = CallScreenShare.off,
    this.notice,
    this.endedReason,
  });

  static const joining = CallSnapshot(
    connection: CallConnection.connecting,
    microphone: true,
    speaking: false,
    participants: [],
  );

  final CallConnection connection;

  /// This device's microphone is on.
  final bool microphone;

  /// This device's camera is on.
  final bool camera;

  /// Where this device's screen sharing is.
  final CallScreenShare screen;

  /// This device is speaking.
  final bool speaking;

  /// The other devices in the call, oldest membership first.
  final List<CallParticipantView> participants;

  /// Something to tell the user that did not end the call.
  final String? notice;

  /// Why the call ended without being left.
  final String? endedReason;
}

/// Which of a device's videos a view shows.
enum CallVideoSource { camera, screen }

/// The size of the frames a video view receives, and the clockwise rotation
/// in degrees that shows them upright.
class CallVideoSize {
  const CallVideoSize(this.width, this.height, [this.rotation = 0]);
  final int width, height, rotation;

  /// Width over height as shown.
  double get aspectRatio => width == 0 || height == 0
      ? 16 / 9
      : rotation % 180 == 0
      ? width / height
      : height / width;
}

/// A texture native code fills with video frames through its sink.
abstract interface class CallVideoTexture {
  int get textureId;
  int get sinkAddress;
  Future<bool> waitForFirstRead();
  Future<void> dispose();
}

/// Makes video textures; unavailable where the platform has none.
abstract interface class CallVideoTextures {
  bool get supported;
  Future<CallVideoTexture> create();
}

/// This device in one room's call.
abstract interface class JoinedCall {
  /// The call's state now and as it changes, until it has ended.
  Stream<CallSnapshot> get updates;
  Future<void> setMicrophone(bool on);

  /// Turns the camera on or off; on asks for camera access the first time.
  Future<void> setCamera(bool on);

  /// Shows another device's video in the texture whose sink is at
  /// [sinkAddress], with each new frame size. Ends when the video does;
  /// nothing reaches the texture after the stream has ended or its
  /// cancellation completed.
  Stream<CallVideoSize> showVideo({
    required String userId,
    required String deviceId,
    required CallVideoSource source,
    required int sinkAddress,
  });

  /// Shows this device's own camera, as it is sent, like [showVideo].
  Stream<CallVideoSize> showOwnCamera(int sinkAddress);

  /// Shows the system's picker, then captures what was picked, shown only
  /// on this device until [shareScreen]. False when the user cancelled.
  Future<bool> previewScreen();

  /// Sends the previewed screen to the call.
  Future<void> shareScreen();

  /// Stops sharing or previewing the screen.
  Future<void> stopScreen();

  /// Shows this device's previewed or shared screen, like [showVideo].
  Stream<CallVideoSize> showOwnScreen(int sinkAddress);

  /// Ends this device's membership; waits until it has ended.
  Future<void> leave();

  /// Leaves in the background and releases the call.
  void dispose();
}

abstract interface class CallBackend {
  /// Whether this device can join calls. Others' calls are shown either way.
  bool get canJoinCalls;

  /// The users in [roomId]'s call, oldest first, as it changes.
  Stream<List<String>> watchRoomCall(String roomId);

  /// Joins [roomId]'s call with the microphone on and the camera off. The
  /// call is returned at once, connecting; a join that fails ends it with
  /// the reason, and leaving it cancels a join still under way.
  Future<JoinedCall> joinCall(String roomId);
}
