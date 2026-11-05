import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

// CPython's integer-seeded MT19937/randbytes sequence keeps the fixture stable
// across the tooling migration. This is synthetic image noise, never a secret.
class _FixtureRandom {
  _FixtureRandom(int seed) {
    state[0] = 19650218;
    for (var i = 1; i < 624; i++) {
      state[i] =
          (1812433253 * (state[i - 1] ^ (state[i - 1] >> 30)) + i) & 0xffffffff;
    }
    var i = 1;
    for (var k = 624; k > 0; k--) {
      state[i] =
          ((state[i] ^ ((state[i - 1] ^ (state[i - 1] >> 30)) * 1664525)) +
              seed) &
          0xffffffff;
      i++;
      if (i >= 624) {
        state[0] = state[623];
        i = 1;
      }
    }
    for (var k = 623; k > 0; k--) {
      state[i] =
          ((state[i] ^ ((state[i - 1] ^ (state[i - 1] >> 30)) * 1566083941)) -
              i) &
          0xffffffff;
      i++;
      if (i >= 624) {
        state[0] = state[623];
        i = 1;
      }
    }
    state[0] = 0x80000000;
  }
  final state = List<int>.filled(624, 0);
  int index = 624;
  int next() {
    if (index >= 624) {
      for (var i = 0; i < 624; i++) {
        final y = (state[i] & 0x80000000) | (state[(i + 1) % 624] & 0x7fffffff);
        state[i] =
            state[(i + 397) % 624] ^ (y >> 1) ^ ((y & 1) == 0 ? 0 : 0x9908b0df);
      }
      index = 0;
    }
    var y = state[index++];
    y ^= y >> 11;
    y ^= (y << 7) & 0x9d2c5680;
    y ^= (y << 15) & 0xefc60000;
    y ^= y >> 18;
    return y & 0xffffffff;
  }
}

int pngCrc32(List<int> bytes) {
  var value = 0xffffffff;
  for (final byte in bytes) {
    value ^= byte;
    for (var i = 0; i < 8; i++) {
      value = (value >> 1) ^ ((value & 1) == 0 ? 0 : 0xedb88320);
    }
  }
  return (value ^ 0xffffffff) & 0xffffffff;
}

Uint8List retentionImage() {
  const size = 768;
  final random = _FixtureRandom(117), pixels = Uint8List(size * size * 4);
  final words = ByteData.sublistView(pixels);
  for (var offset = 0; offset < pixels.length; offset += 4) {
    words.setUint32(offset, random.next(), Endian.little);
  }
  final rows = BytesBuilder(copy: false);
  for (var offset = 0; offset < pixels.length; offset += size * 4) {
    rows.addByte(0);
    rows.add(Uint8List.sublistView(pixels, offset, offset + size * 4));
  }
  List<int> chunk(String kind, List<int> body) {
    final content = [...ascii.encode(kind), ...body],
        length = ByteData(4)..setUint32(0, body.length),
        crc = ByteData(4)..setUint32(0, pngCrc32(content));
    return [
      ...length.buffer.asUint8List(),
      ...content,
      ...crc.buffer.asUint8List(),
    ];
  }

  final header = ByteData(13)
    ..setUint32(0, size)
    ..setUint32(4, size)
    ..setUint8(8, 8)
    ..setUint8(9, 6);
  return Uint8List.fromList([
    137,
    80,
    78,
    71,
    13,
    10,
    26,
    10,
    ...chunk('IHDR', header.buffer.asUint8List()),
    ...chunk('IDAT', ZLibEncoder().convert(rows.takeBytes())),
    ...chunk('IEND', []),
  ]);
}
