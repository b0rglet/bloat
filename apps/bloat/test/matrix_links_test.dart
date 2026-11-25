import 'dart:math';

import 'package:bloat/core/matrix_links.dart';
import 'package:flutter_test/flutter_test.dart';

List<(int, int)> _spans(Iterable<Match> matches) => [
  for (final match in matches) (match.start, match.end),
];

void main() {
  test('link scan finds exactly the matches of the link pattern', () {
    final samples = [
      '',
      'See https://example.org/a_(b), then #room:example.org.',
      'HTTPS://EXAMPLE.ORG matrix:r/room:example.org MATRIX:u/a:b',
      '@alice:example.org,@bob:[::1]:8448 !opaque:example.org',
      'mail@example.org a#b:c.d x!y:z.w _@a:b.c',
      '!!!#room:example.org !!a:b !:b !a: !a:! #a:b.c:99999',
      'h ht http http:// https:/ m matrix matrix: mhttps://a.b',
      '𝐀@a:b.c  @a:b.c #r:s.t httpſ://a.b',
      '!${'!' * 300}:example.org',
    ];
    const alphabet = [
      ...['!', '#', '@', ':', '.', '-', '[', ']', '/', ' ', '\n', '<', '>'],
      ...['?', 'a', 'B', '7', 'h', 'H', 't', 'p', 's', 'm', 'M', 'x', 'ſ', 'é'],
      ...['http://', 'https://', 'matrix:', ':a.b', '[::1]'],
    ];
    final random = Random(20261125);
    for (var sample = 0; sample < 5000; sample++) {
      samples.add(
        [
          for (var length = random.nextInt(24); length > 0; length--)
            alphabet[random.nextInt(alphabet.length)],
        ].join(),
      );
    }
    var matches = 0;
    for (final sample in samples) {
      final expected = _spans(matrixTextLink.allMatches(sample));
      expect(_spans(matrixTextLinks(sample)), expected, reason: sample);
      matches += expected.length;
    }
    // The generated corpus must exercise links, not only text without any.
    expect(matches, greaterThan(1000));
  });

  test('link scan stays linear on text that restarts the address pattern', () {
    for (final sample in [
      '!' * 60000,
      '!(' * 30000,
      '!a' * 30000,
      '${'!' * 254}:!' * 234,
      '!${'a' * 30000}:${'b' * 30000}!',
    ]) {
      final watch = Stopwatch()..start();
      matrixTextLinks(sample).take(32).toList();
      // The pattern alone needs more than a minute for the first sample.
      expect(
        watch.elapsed,
        lessThan(const Duration(seconds: 2)),
        reason: '${sample.length} characters',
      );
    }
  });
}
