import 'package:bloat/features/timeline/markup_budget.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:html/dom.dart' as html;
import 'package:html/parser.dart' as html;

// The same inputs and expectations are asserted for the Rust implementation in
// packages/bloat_matrix/rust/vendor/matrix-sdk-ui/src/lib.rs.
String linkedList(int items) =>
    '<ul>${[for (var i = 0; i < items; i++) '<li><a href="https://example.org/$i">item $i</a></li>'].join()}</ul>';

String paragraphs(int count) => [
  for (var i = 0; i < count; i++)
    '<p>paragraph $i with <strong>bold</strong> text</p>',
].join();

String table(int rows, int columns) =>
    '<table><thead><tr>${[for (var c = 0; c < columns; c++) '<th>head $c</th>'].join()}</tr></thead><tbody>'
    '${[
      for (var r = 0; r < rows; r++) '<tr>${[for (var c = 0; c < columns; c++) '<td><code>r$r c$c</code></td>'].join()}</tr>',
    ].join()}'
    '</tbody></table>';

String openFormatting(int count) =>
    [for (var i = 0; i < count; i++) '<b a$i>'].join();

/// F130: every list item closes the previous one, including the formatting
/// elements opened in it, and re-creates all of them. The previous budget
/// accepted this.
String recreatedInListItems() => '<li>${openFormatting(128)}${'<li>x' * 1900}';

/// Formatting elements stay in the parser's list after the paragraph that
/// contained them closes, so every following block re-creates all of them.
/// This is the most expensive input the budget accepts.
String worstAccepted() {
  final prefix = '<p>${openFormatting(8)}';
  final blocks = (2048 - '<'.allMatches(prefix).length) ~/ 2;
  return '$prefix${'<div>x</div>' * blocks}';
}

int nodeCount(html.Node root) {
  var count = 0;
  final pending = <html.Node>[root];
  while (pending.isNotEmpty) {
    final node = pending.removeLast();
    count++;
    pending.addAll(node.nodes);
  }
  return count;
}

void main() {
  test('ordinary rich messages keep their formatting', () {
    for (final markup in [
      linkedList(65),
      paragraphs(65),
      table(30, 5),
      '${'<br />' * 130}<span data-mx-spoiler>text</span>',
      '<ul>${'<li>line</li>' * 200}</ul>',
      '<p>${'1 < 2 and 3 > 2 ' * 200}</p>',
      '${'<div>' * 64}x${'</div>' * 64}<br>',
      '${openFormatting(8)}${'<p>x</p>' * 100}${'</b>' * 8}',
      '<b title="</b>">x</b>' * 100,
      '<A HREF=https://example.org/>x</a>' * 100,
      // Small markup is accepted even when it is not strictly nested.
      '<p>a<p>b<!-- c --><li>d<script>e</script>',
    ]) {
      expect(withinMarkupBudget(markup), isTrue, reason: markup);
    }
  });

  test('deep nesting and formatting re-creation stay out of the parser', () {
    for (final markup in [
      // F129: nesting.
      '${'<div>' * 65}x${'</div>' * 65}',
      '<i>' * 20000,
      // F130: open formatting elements re-created in every list item or
      // paragraph.
      recreatedInListItems(),
      [for (var i = 0; i < 1000; i++) '<b a$i><p>'].join(),
      '${openFormatting(9)}${'<p>x</p>' * 100}',
      // End tags that the parser ignores or never sees.
      '<div><!--</div>-->' * 100,
      '<span><div></span>' * 50,
      '<b title="</b>">x' * 100,
      '<b title=</b>x' * 100,
      '${'<p>x</p>' * 64}<textarea><b></b></textarea>',
      '${'<p>x</p>' * 64}<p>a</>b</p>',
      '<p>${'x' * 64000}</p>',
    ]) {
      expect(
        withinMarkupBudget(markup),
        isFalse,
        reason: markup.substring(0, markup.length.clamp(0, 80)),
      );
    }
  });

  test('bytes are counted in UTF-8, as in Rust', () {
    expect(withinMarkupBudget('é' * 32000), isTrue);
    expect(withinMarkupBudget('é' * 32001), isFalse);
    expect(withinMarkupBudget('😀' * 16000), isTrue);
    expect(withinMarkupBudget('😀' * 16001), isFalse);
  });

  test('the most expensive accepted markup parses quickly', () {
    final markup = worstAccepted();
    expect(withinMarkupBudget(markup), isTrue);
    expect(withinMarkupBudget('<i a>$markup'), isFalse);
    final stopwatch = Stopwatch()..start();
    final fragment = html.parseFragment(markup);
    stopwatch.stop();
    // Each tag re-creates at most eight formatting elements.
    expect(nodeCount(fragment), lessThanOrEqualTo(2048 * (8 + 2)));
    expect(stopwatch.elapsedMilliseconds, lessThan(500));
  });
}
