/// Manual transport fixtures. Historical FRB comparison data lives in docs.
library;

import 'dart:typed_data';

import 'src/ffi/bindings.dart' as ffi;
import 'src/ffi/transport.dart';
import 'src/ffi/wire.dart';
import 'src/models.dart';
export 'src/models.dart';

class ManualTransport {
  static Future<void> initialize() async {
    NativeTransport.instance;
  }

  int scalar(int value) => ffi.bloat_scalar(value);
  Future<void> empty() => NativeTransport.instance.call(64, 0, null, (r) {});
  WireWriter _arguments(int rows, int body, int sequence) => WireWriter()
    ..u32(rows)
    ..u32(body)
    ..u32(sequence);
  Future<Uint8List> bytes(int rows, int bodyBytes, int sequence) =>
      NativeTransport.instance.call(
        60,
        0,
        _arguments(rows, bodyBytes, sequence),
        (r) {
          final length = r.u32();
          if (length > r.bytes.length - r.offset) {
            throw const FormatException('Truncated bytes.');
          }
          final bytes = Uint8List.fromList(
            Uint8List.sublistView(r.bytes, r.offset, r.offset + length),
          );
          r.offset += length;
          return bytes;
        },
      );
  Future<TimelineUpdate> timeline(int rows, int bodyBytes, int sequence) =>
      NativeTransport.instance.call(
        61,
        0,
        _arguments(rows, bodyBytes, sequence),
        readTimelineUpdate,
      );
  Future<List<RoomSummary>> rooms(int rows) => NativeTransport.instance.call(
    62,
    0,
    WireWriter()..u32(rows),
    (r) => r.list(() => readRoomSummary(r)),
  );
  Stream<TimelineUpdate> stream(int rows, int bodyBytes, int batches) =>
      NativeTransport.instance.watch(
        63,
        0,
        _arguments(rows, bodyBytes, batches),
        readTimelineUpdate,
      );
  Future<void> close() async {} // Each request owns its own bounded stream.
}
