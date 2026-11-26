import 'dart:convert';
import 'dart:typed_data';

import 'history_backend.dart';

enum HistoryExportFormat { text, json }

/// Encodes a chronologically ordered SDK snapshot directly to a destination.
/// Only one message and one output chunk are held at a time. Awaiting every
/// write provides backpressure all the way to the native history stream.
class HistoryExportWriter {
  HistoryExportWriter({
    required this.roomId,
    required this.format,
    required this.write,
  });

  final String roomId;
  final HistoryExportFormat format;
  final Future<void> Function(Uint8List) write;
  int messages = 0;
  bool _started = false, _finished = false;
  static const chunkBytes = 64 * 1024;
  var _buffer = Uint8List(chunkBytes);
  int _buffered = 0;

  Future<void> start() async {
    if (_started) throw StateError('Export has already started.');
    _started = true;
    if (format == HistoryExportFormat.json) {
      await _write(
        '{"format":"bloat-cached-text-v2","room_id":${jsonEncode(roomId)},'
        '"scope":"locally cached decrypted text; attachments and unavailable history excluded",'
        '"messages":[',
      );
    } else {
      await _write(
        'Bloat conversation export\nRoom: $roomId\n'
        'Scope: locally cached decrypted text only. Attachments and unavailable history are excluded.\n\n',
      );
    }
  }

  Future<void> add(HistoryMessage message) async {
    if (!_started || _finished) throw StateError('Export is not writable.');
    await _write(
      format == HistoryExportFormat.json
          ? '${messages == 0 ? '' : ','}${jsonEncode(_record(message))}'
          : _textRecord(message),
    );
    messages++;
  }

  Future<void> finish() async {
    if (!_started || _finished) throw StateError('Export is not writable.');
    if (format == HistoryExportFormat.json) await _write(']}\n');
    await _flush();
    _finished = true;
  }

  Future<void> _write(String value) async {
    final bytes = utf8.encode(value);
    var offset = 0;
    while (offset < bytes.length) {
      final available = chunkBytes - _buffered;
      final remaining = bytes.length - offset;
      final count = remaining < available ? remaining : available;
      _buffer.setRange(_buffered, _buffered + count, bytes, offset);
      _buffered += count;
      offset += count;
      if (_buffered == chunkBytes) await _flush();
    }
  }

  Future<void> _flush() async {
    if (_buffered == 0) return;
    await write(Uint8List.sublistView(_buffer, 0, _buffered));
    // Each destination write owns stable bytes, even if it retains the chunk.
    _buffer = Uint8List(chunkBytes);
    _buffered = 0;
  }
}

String _textRecord(HistoryMessage message) =>
    '[${message.timestamp?.toUtc().toIso8601String() ?? 'Unknown time'}] ${message.senderId}\n'
    '  ${message.body.replaceAll(RegExp(r'\r\n|[\n\r\u0085\u2028\u2029]'), '\n  ')}\n\n';

Map<String, Object?> _record(HistoryMessage message) => {
  'event_id': message.eventId,
  'sender_id': message.senderId,
  'timestamp': message.timestamp?.toUtc().toIso8601String(),
  'body': message.body,
};
