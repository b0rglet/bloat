/// Room calls as the app sees them, without Matrix SDK objects.
library;

enum CallConnection { connecting, connected, reconnecting, ended }

/// Another device in a joined call.
class CallParticipantView {
  const CallParticipantView({
    required this.userId,
    required this.deviceId,
    required this.connected,
    required this.speaking,
    required this.microphone,
  });

  final String userId;
  final String deviceId;

  /// Connected to the call's media, not only a member of the call.
  final bool connected;
  final bool speaking;

  /// Sends unmuted microphone audio.
  final bool microphone;
}

/// A joined call's state.
class CallSnapshot {
  const CallSnapshot({
    required this.connection,
    required this.microphone,
    required this.speaking,
    required this.participants,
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

  /// This device is speaking.
  final bool speaking;

  /// The other devices in the call, oldest membership first.
  final List<CallParticipantView> participants;

  /// Why the call ended without being left.
  final String? endedReason;
}

/// This device in one room's call.
abstract interface class JoinedCall {
  /// The call's state now and as it changes, until it has ended.
  Stream<CallSnapshot> get updates;
  Future<void> setMicrophone(bool on);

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
