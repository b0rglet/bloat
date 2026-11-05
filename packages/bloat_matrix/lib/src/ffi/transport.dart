import 'dart:async';
import 'dart:ffi';
import 'dart:isolate';
import 'dart:typed_data';

import '../models.dart';
import 'bindings.dart' as ffi;
import 'wire.dart';

const released = CoreError(
  kind: CoreErrorKind.closed,
  message: 'This Matrix resource has been released.',
  retryable: false,
);

class NativeHandle implements Finalizable {
  NativeHandle(this._id) {
    _finalizer.attach(this, Pointer<Void>.fromAddress(_id), detach: this);
  }
  static final _finalizer = NativeFinalizer(
    Native.addressOf(ffi.bloat_handle_finalize),
  );
  final int _id;
  bool _disposed = false;
  void dispose() {
    if (!_disposed) {
      _disposed = true;
      _finalizer.detach(this);
      NativeTransport._instance?._cancelOwner(this);
      ffi.bloat_handle_release(_id);
    }
  }
}

int handleId(NativeHandle value) => value._id;
bool isReleased(NativeHandle value) => value._disposed;

class _Job<T> {
  _Job(this.decode, this.owner, {required bool streaming})
    : result = streaming ? null : Completer<T>(),
      output = streaming ? StreamController<T>() : null,
      done = streaming ? Completer<void>() : null;
  final T Function(WireReader) decode;
  final NativeHandle? owner;
  final Completer<T>? result;
  final Completer<void>? done;
  final StreamController<T>? output;
  final pending = <List<dynamic>>[];
  int token = 0;
  bool cancelled = false, paused = false;
}

/// Direct Future completion; bounded streams acknowledge each VM-owned buffer
/// only after decoding, or after resuming a paused subscription. The VM reclaims
/// replies dropped during isolate shutdown, without calling a stale callback.
class NativeTransport {
  NativeTransport() {
    if (NativeApi.majorVersion != 2 || ffi.bloat_abi_version() != 14) {
      throw StateError('Unsupported Matrix native ABI.');
    }
    _port = RawReceivePort(_receive, 'Bloat Matrix')..keepIsolateAlive = false;
  }
  static NativeTransport? _instance;
  static NativeTransport get instance => _instance ??= NativeTransport();
  late final RawReceivePort _port;
  int _next = 1;
  final _jobs = <int, _Job<dynamic>>{};

  void _cancel(_Job<dynamic> job) {
    job.cancelled = true;
    if (job.token != 0) ffi.bloat_cancel(job.token);
    while (job.pending.isNotEmpty) {
      _receive(job.pending.removeAt(0));
    }
  }

  void _cancelOwner(NativeHandle owner) {
    for (final job in _jobs.values.toList()) {
      if (identical(job.owner, owner) && !job.cancelled) {
        // Disposing a stream owner is normal shutdown. Pending requests still
        // need an error, but stream consumers should receive onDone.
        if (job.output == null) _fail(job, released);
        _cancel(job);
      }
    }
  }

  void _receive(dynamic raw) {
    final message = raw as List<dynamic>;
    final id = message[0] as int, kind = message[1] as int;
    final packet = Pointer<Void>.fromAddress(message[2] as int);
    final bytes = message[3] as Uint8List?;
    final job = _jobs[id];
    if (job != null && !job.cancelled && job.paused) {
      job.pending.add(message);
      return;
    }
    var claim = 0;
    try {
      if (job == null || job.cancelled) return;
      if (kind == 2) return;
      if (job.owner?._disposed == true) throw released;
      if (bytes == null || bytes.isEmpty || bytes[0] != 14) {
        throw const FormatException('Invalid native frame.');
      }
      final reader = WireReader(Uint8List.sublistView(bytes, 1));
      if (kind == 3) {
        final error = readCoreError(reader);
        reader.finish();
        _fail(job, error);
      } else if (kind == 0 || kind == 1) {
        final value = job.decode(reader);
        reader.finish();
        if (value is NativeHandle) claim = value._id;
        // Acknowledge while the external typed data is guaranteed reachable by
        // the Handle argument; its native finalizer owns the bytes until GC.
        if (!ffi.bloat_buffer_ack(packet, claim, bytes)) {
          if (value is NativeHandle) value.dispose();
          throw const FormatException('Unowned native handle.');
        }
        claim = -1;
        if (kind == 0) {
          job.result!.complete(value);
        } else {
          job.output!.add(value);
        }
      } else {
        throw const FormatException('Invalid native event.');
      }
    } catch (error, stack) {
      if (job != null) {
        _fail(
          job,
          error is CoreError
              ? error
              : const CoreError(
                  kind: CoreErrorKind.storage,
                  message: 'The native Matrix reply could not be read.',
                  retryable: false,
                ),
          stack,
        );
        job.cancelled = true;
        ffi.bloat_cancel(job.token);
      }
    } finally {
      if (packet.address != 0 && claim != -1) {
        ffi.bloat_buffer_ack(packet, 0, bytes!);
      }
      if (kind != 1 && job != null) _finish(id, job);
    }
  }

  void _finish(int id, _Job<dynamic> job) {
    _jobs.remove(id);
    if (job.done?.isCompleted == false) job.done!.complete();
    if (job.output != null) unawaited(job.output!.close());
    if (_jobs.isEmpty) _port.keepIsolateAlive = false;
  }

  void _fail(_Job<dynamic> job, Object error, [StackTrace? stack]) {
    if (job.output != null) {
      job.output!.addError(error, stack);
    } else if (!job.result!.isCompleted) {
      job.result!.completeError(error, stack);
    }
  }

  void _begin<T>(int id, _Job<T> job, int op, int handle, WireWriter? writer) {
    try {
      final bytes = writer?.finish();
      final packet = ffi.bloat_buffer_new(bytes?.length ?? 0);
      if (packet.address == 0) {
        throw const CoreError(
          kind: CoreErrorKind.storage,
          message: 'Native request is too large.',
          retryable: false,
        );
      }
      try {
        if (bytes != null && bytes.isNotEmpty) {
          ffi
              .bloat_buffer_data(packet)
              .asTypedList(bytes.length)
              .setAll(0, bytes);
        }
      } catch (_) {
        ffi.bloat_buffer_free(packet);
        rethrow;
      }
      _jobs[id] = job;
      _port.keepIsolateAlive = true;
      job.token = ffi.bloat_request(
        op,
        handle,
        packet,
        id,
        _port.sendPort.nativePort,
        NativeApi.postCObject.cast(),
      );
      if (job.token == 0) {
        throw const CoreError(
          kind: CoreErrorKind.storage,
          message: 'Too many native Matrix requests.',
          retryable: true,
        );
      }
    } catch (error, stack) {
      _fail(job, error, stack);
      _finish(id, job);
    }
  }

  Future<T> call<T>(
    int op,
    int handle,
    WireWriter? args,
    T Function(WireReader) decode, {
    NativeHandle? owner,
  }) {
    final job = _Job<T>(decode, owner, streaming: false), id = _next++;
    _begin(id, job, op, handle, args);
    return job.result!.future;
  }

  Stream<T> watch<T>(
    int op,
    int handle,
    WireWriter? args,
    T Function(WireReader) decode, {
    NativeHandle? owner,
  }) {
    final job = _Job<T>(decode, owner, streaming: true), id = _next++;
    job.output!.onListen = () => _begin(id, job, op, handle, args);
    job.output!.onPause = () {
      job.paused = true;
    };
    job.output!.onResume = () {
      job.paused = false;
      while (!job.paused && job.pending.isNotEmpty) {
        _receive(job.pending.removeAt(0));
      }
    };
    job.output!.onCancel = () {
      _cancel(job);
      return job.done!.future;
    };
    return job.output!.stream;
  }
}
