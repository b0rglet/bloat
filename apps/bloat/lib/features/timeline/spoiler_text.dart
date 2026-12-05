import 'package:html/dom.dart' as html;
import 'package:html/parser.dart' as html;

const _blocks = {
  'p', 'div', 'li', 'ul', 'ol', 'blockquote', 'pre', 'table', 'tr', //
  'h1', 'h2', 'h3', 'h4', 'h5', 'h6', 'hr',
};

/// A message's text to copy with its spoilers still hidden: the formatted
/// body's text with each spoiler written as `[Spoiler]`, or with its reason,
/// as the timeline shows it before it is revealed. Null when the message has
/// no spoiler, so its body is copied as it is.
String? textWithoutSpoilers(String? formattedBody) {
  if (formattedBody == null ||
      !formattedBody.toLowerCase().contains('data-mx-spoiler')) {
    return null;
  }
  final out = StringBuffer();
  var lineEnded = true;
  void write(String value) {
    if (value.isEmpty) return;
    out.write(value);
    lineEnded = value.endsWith('\n');
  }

  void endLine() {
    if (!lineEnded) write('\n');
  }

  void walk(html.Node node) {
    if (node is html.Text) {
      write(node.text);
      return;
    }
    if (node is! html.Element) return;
    final tag = node.localName;
    // A reply's quoted fallback is not part of what the message says.
    if (tag == 'mx-reply') return;
    if (tag == 'span' && node.attributes.containsKey('data-mx-spoiler')) {
      final reason = node.attributes['data-mx-spoiler']!.trim();
      write(reason.isEmpty ? '[Spoiler]' : '[Spoiler: $reason]');
      return;
    }
    if (tag == 'br') {
      write('\n');
      return;
    }
    final block = _blocks.contains(tag);
    if (block) endLine();
    if (tag == 'li') write('• ');
    for (final child in node.nodes) {
      walk(child);
    }
    if (block) endLine();
  }

  for (final node in html.parseFragment(formattedBody).nodes) {
    walk(node);
  }
  return out.toString().trim();
}
