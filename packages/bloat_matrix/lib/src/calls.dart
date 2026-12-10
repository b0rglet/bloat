part of 'client.dart';

/// Where a joined call is.
enum CallPhase { connecting, connected, reconnecting, ended }

/// Another device in a joined call.
class CallMember {
  const CallMember({
    required this.userId,
    required this.deviceId,
    required this.bloat,
    required this.connected,
    required this.speaking,
    required this.microphone,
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
}

/// Everything shown about a joined call.
class CallState {
  const CallState({
    required this.phase,
    required this.microphone,
    required this.speaking,
    required this.members,
    required this.endedReason,
  });

  final CallPhase phase;

  /// This device's microphone is on.
  final bool microphone;

  /// This device is speaking.
  final bool speaking;

  /// The other devices in the call, oldest membership first.
  final List<CallMember> members;

  /// Why the call ended without being left.
  final String? endedReason;
}

CallState readCallState(WireReader r) {
  final phase = r.u32();
  if (phase >= CallPhase.values.length) {
    throw const FormatException('Unknown call phase.');
  }
  return CallState(
    phase: CallPhase.values[phase],
    microphone: r.boolean(),
    speaking: r.boolean(),
    members: r.list(
      () => CallMember(
        userId: r.string(),
        deviceId: r.string(),
        bloat: r.boolean(),
        connected: r.boolean(),
        speaking: r.boolean(),
        microphone: r.boolean(),
      ),
    ),
    endedReason: r.optional(r.string),
  );
}

/// This device's membership in one room's call, with its microphone and
/// speakers. [leave] or [dispose] ends it; disposing its session does too.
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
