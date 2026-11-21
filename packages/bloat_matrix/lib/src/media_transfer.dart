part of 'client.dart';

const _mediaChunkBytes = 256 * 1024;

extension ChunkedMediaOperations on ChatSession {
  Future<void> sendAttachmentStream({
    required String roomId,
    required String name,
    required String mime,
    required int size,
    required Stream<Uint8List> chunks,
    String? threadRoot,
    String? caption,
  }) async {
    if (size <= 0) {
      throw ArgumentError.value(size, 'size', 'Attachment is empty');
    }
    final transfer = await _call(
      180,
      WireWriter()
        ..string(roomId)
        ..string(name)
        ..string(mime)
        ..u64(size)
        ..optionalString(threadRoot),
      (r) => _MediaTransfer._(r.u64()),
    );
    var offset = 0;
    try {
      await for (final bytes in chunks) {
        for (var start = 0; start < bytes.length; start += _mediaChunkBytes) {
          final end = (start + _mediaChunkBytes).clamp(0, bytes.length);
          final chunk = Uint8List.sublistView(bytes, start, end);
          if (chunk.length > size - offset) {
            throw StateError('The selected file changed size.');
          }
          await transfer.call(
            181,
            WireWriter()
              ..u64(offset)
              ..payload(chunk),
            (r) {},
          );
          offset += chunk.length;
        }
      }
      if (offset != size) throw StateError('The selected file changed size.');
      await transfer.call(182, WireWriter()..optionalString(caption), (r) {});
    } finally {
      transfer.dispose();
    }
  }

  Stream<Uint8List> downloadAttachmentStream({
    required String roomId,
    required String messageId,
    required String contentRevision,
  }) => _watch(
    184,
    WireWriter()
      ..string(roomId)
      ..string(messageId)
      ..optionalString(contentRevision),
    (r) => _MediaTransfer._(r.u64(), size: r.u64()),
  ).asyncExpand(_readAttachmentTransfer);
}

Stream<Uint8List> _readAttachmentTransfer(_MediaTransfer transfer) async* {
  final size = transfer.size;
  try {
    for (var offset = 0; offset < size;) {
      final length = (size - offset).clamp(0, _mediaChunkBytes);
      final bytes = await transfer.call(
        185,
        WireWriter()
          ..u64(offset)
          ..u32(length),
        (r) => r.payload(),
      );
      if (bytes.isEmpty || bytes.length > length) {
        throw StateError('The attachment transfer ended unexpectedly.');
      }
      offset += bytes.length;
      yield bytes;
    }
  } finally {
    transfer.dispose();
  }
}

class _MediaTransfer extends NativeHandle {
  _MediaTransfer._(super.id, {this.size = 0});
  final int size;
  Future<T> call<T>(
    int operation,
    WireWriter? input,
    T Function(WireReader) decode,
  ) => isReleased(this)
      ? Future.error(released)
      : NativeTransport.instance.call(
          operation,
          handleId(this),
          input,
          decode,
          owner: this,
        );
}
