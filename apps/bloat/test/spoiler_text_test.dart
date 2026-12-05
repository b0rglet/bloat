import 'package:bloat/features/timeline/spoiler_text.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('copied text hides each spoiler as the timeline does', () {
    expect(textWithoutSpoilers(null), isNull);
    expect(textWithoutSpoilers('<b>no secrets</b>'), isNull);
    expect(
      textWithoutSpoilers(
        '<mx-reply><blockquote>quoted</blockquote></mx-reply>'
        '<p>Plot: <span data-mx-spoiler>Bob did it</span></p>'
        '<p>Ending: <span data-mx-spoiler="season 2">they win</span><br>'
        'Cast:</p><ul><li>Ada</li><li>Bob</li></ul>',
      ),
      'Plot: [Spoiler]\nEnding: [Spoiler: season 2]\nCast:\n• Ada\n• Bob',
    );
  });
}
