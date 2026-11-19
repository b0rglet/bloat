// Deterministic streaming test data; neither side collects the complete body.
import 'dart:async';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

Stream<List<int>> fixtureBytes(int length) async* {
  for (var offset = 0; offset < length; offset += 65536) {
    final count = (length - offset).clamp(0, 65536);
    yield Uint8List.fromList(
      List.generate(count, (index) => (offset + index) % 251),
    );
  }
}

Future<String> verifyFixtureBytes(Stream<List<int>> stream, int length) async {
  final result = Completer<Digest>();
  final hash = sha256.startChunkedConversion(_DigestSink(result));
  var offset = 0;
  await for (final chunk in stream) {
    for (var index = 0; index < chunk.length; index++) {
      if (chunk[index] != (offset + index) % 251) {
        throw StateError('Media content changed at byte ${offset + index}.');
      }
    }
    hash.add(chunk);
    offset += chunk.length;
  }
  hash.close();
  if (offset != length) {
    throw StateError('Expected $length media bytes, received $offset.');
  }
  return (await result.future).toString();
}

class _DigestSink implements Sink<Digest> {
  _DigestSink(this.result);
  final Completer<Digest> result;
  @override
  void add(Digest digest) => result.complete(digest);
  @override
  void close() {}
}
