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

String attributes(int count, [int first = 0]) =>
    [for (var i = first; i < first + count; i++) ' a$i'].join();

/// F130: every list item closes the previous one, including the formatting
/// elements opened in it, and re-creates all of them. The previous budget
/// accepted this.
String recreatedInListItems() => '<li>${openFormatting(128)}${'<li>x' * 1900}';

/// Formatting elements stay in the parser's list after the paragraph that
/// contained them closes, so every following block re-creates all of them
/// with their attributes. These are the most expensive inputs the budget
/// accepts for strictly nested and for small markup.
String worstAccepted() {
  final formatting = [
    for (var i = 0; i < 8; i++) '<b${attributes(32, i * 32)}>',
  ].join();
  final prefix = '<p>$formatting';
  final blocks = (2048 - '<'.allMatches(prefix).length) ~/ 2;
  return '$prefix${'<div>x</div>' * blocks}';
}

String worstAcceptedSmall() {
  final formatting = [
    for (var i = 0; i < 63; i++) '<b${attributes(32, i * 32)}>',
  ].join();
  return '<p>${formatting}x${'<p>y' * 64}';
}

/// The nodes of the parsed tree and the attributes its elements carry: the
/// work the parser did, which rendering repeats.
({int nodes, int attributes}) treeSize(html.Node root) {
  var nodes = 0;
  var attributes = 0;
  final pending = <html.Node>[root];
  while (pending.isNotEmpty) {
    final node = pending.removeLast();
    nodes++;
    attributes += node.attributes.length;
    pending.addAll(node.nodes);
  }
  return (nodes: nodes, attributes: attributes);
}

/// The tree sizes are what bounds the parser's work. Under `flutter test` the
/// worst accepted input parsed in 0.12 to 0.27 s alone and in 0.52 s with the
/// whole suite running on the Windows x64 host, and the rejected F130 inputs
/// in 0.5 to 1.5 s, so the wall-clock bound only catches a parser that has
/// become super-linear. The Rust test uses the same bound.
const slowParse = Duration(seconds: 5);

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
      // Small markup is accepted even when it is not strictly nested; its
      // comments and doctypes end where the tokenizer ends them.
      '<p>a<p>b<!-- c --><li>d<!-->e<!--->f<!-- g --!>h<!DOCTYPE x "y>z',
      // Optional end tags, as bots and bridges write them.
      '<ul>${'<li>item' * 200}</ul>',
      '<ol>${[for (var i = 0; i < 100; i++) '<li><a href="https://example.org/$i">$i</a>'].join()}</ol>',
      '<p>paragraph' * 300,
      '<dl>${'<dt>term<dd>definition' * 150}</dl>',
      '<table>${'<tr><td>a</td><td>b</td></tr>' * 100}</table>',
      '<b${attributes(32)}>x</b>',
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
      // Attributes are copied into every re-created element, and the
      // tokenizer reads all of them even when the input ends in the tag.
      '<b${attributes(33)}>x</b>',
      '<p><b${' x' * 15000}>x',
      '<p>x</p><b${attributes(33)}',
      // Comments and doctypes cannot hide a tag from the scanner.
      '<!-- <b x=" --><b${attributes(33)}>x',
      '<!--><b${attributes(33)}>x',
      '<!---><b${attributes(33)}>x',
      '<!-- a --!><b${attributes(33)}>x',
      '<!DOCTYPE x "y>z"><b${attributes(33)}>x',
      // Raw text and other unmodelled elements, also in small markup.
      '<p>a</p><script>b</script>',
      '<style>p{}</style>',
      // Implied end tags never close a special or formatting element for an
      // end tag the parser ignores or restructures.
      '<span><p>x</span>${'<p>y</p>' * 64}',
      '<b><p>x</b>${'<p>y</p>' * 64}',
      '<ul>${'<li><b>x' * 70}',
      // End tags whose element the parser may already have closed or ignored
      // close no implied element: a li or dd start tag closes an open p,
      // table parts are ignored outside a table, and a heading start tag
      // closes the heading on top. Each of these nested the parsed tree
      // hundreds of levels deep.
      '<p><li></p><p><dd></p>' * 340,
      '<td><li><dd></td>' * 500,
      '<p><li><dd></p>' * 500,
      '<caption><dd><li></caption>' * 500,
      '<h1><h2></h2><dd></h1>' * 300,
      // A nested button closes the list around it, and a table closes the
      // lists foster-parented into it.
      '<button><ul><button></button><li><dd></ul></button>' * 150,
      '<table><ul><tr></tr><li><dd></ul></table>' * 150,
      // So long runs of paragraphs or cells without end tags keep their
      // formatting only in lists or within 128 '<'.
      '<div>${'<p>x' * 130}</div>',
      '<table>${'<tr><td>a<td>b<th>c' * 100}</table>',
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
    // Each tag re-creates at most eight formatting elements, each with at most
    // 32 attributes.
    final size = treeSize(fragment);
    expect(size.nodes, lessThanOrEqualTo(2048 * (8 + 2)));
    expect(size.attributes, lessThanOrEqualTo(2048 * 8 * 32));
    expect(stopwatch.elapsed, lessThan(slowParse));

    final small = worstAcceptedSmall();
    expect(small.length, lessThanOrEqualTo(64000));
    expect(withinMarkupBudget(small), isTrue);
    final smallStopwatch = Stopwatch()..start();
    final smallFragment = html.parseFragment(small);
    smallStopwatch.stop();
    // At most 128 tags: each of 64 blocks re-creates at most 63 elements, each
    // with at most 32 attributes.
    final smallSize = treeSize(smallFragment);
    expect(smallSize.nodes, lessThanOrEqualTo(128 * 64 * 2));
    expect(smallSize.attributes, lessThanOrEqualTo(128 * 64 * 32));
    expect(smallStopwatch.elapsed, lessThan(slowParse));
  });
}
