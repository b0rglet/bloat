// Formatted bodies reach the HTML parser only within this budget. The parser
// re-creates every open formatting element (b, a, code, ...) in each block
// that follows it, and the sanitizer and renderers recurse over the tree, so
// the work depends on the structure of the markup, not on its length.
//
// The rule: at most 64,000 UTF-8 bytes, and either
//  * at most 128 '<' characters of any kind, or
//  * at most 2,048 '<' characters in strictly nested markup with at most 64
//    open elements, of which at most 8 are formatting elements.
//
// Strictly nested markup has no comments, doctypes or processing instructions;
// every end tag closes the most recently opened element that is still open;
// and it has no element that switches the tokenizer or the insertion mode
// (raw text, RCDATA, plaintext, SVG and MathML, template, select). Tags are
// found exactly as the HTML tokenizer finds them, including quoted attribute
// values that contain '<' or '>'. The parser then never holds more open
// elements than the scanner (apart from table sections it implies), and its
// list of active formatting elements never exceeds the scanner's count. Each
// re-creation therefore adds at most 8 nodes, once per tag at most.
//
// The same rule is implemented in Rust in
// packages/bloat_matrix/rust/vendor/matrix-sdk-ui/src/lib.rs
// (markup_within_budget). Keep both exactly equivalent: the same limits, the
// same tokenization (ASCII letters start a tag name, tag names compare ASCII
// case-insensitively) and the same void, formatting and refused element lists.

const _maxBytes = 64000;
const _anyMarkup = 128;
const _nestedMarkup = 2048;
const _maxDepth = 64;
const _maxFormatting = 8;

/// Elements the parser inserts without keeping them open.
const _voidElements = {
  'area',
  'base',
  'basefont',
  'bgsound',
  'br',
  'col',
  'embed',
  'frame',
  'hr',
  'img',
  'input',
  'keygen',
  'link',
  'meta',
  'param',
  'source',
  'track',
  'wbr',
};

/// The HTML parser's formatting elements, which it re-creates in later blocks.
const _formattingElements = {
  'a',
  'b',
  'big',
  'code',
  'em',
  'font',
  'i',
  'nobr',
  's',
  'small',
  'strike',
  'strong',
  'tt',
  'u',
};

/// Elements whose content the scanner does not model.
const _refusedElements = {
  'iframe',
  'math',
  'noembed',
  'noframes',
  'noscript',
  'optgroup',
  'option',
  'plaintext',
  'script',
  'select',
  'style',
  'svg',
  'template',
  'textarea',
  'title',
  'xmp',
};

/// Whether [html] may be handed to the HTML parser. Otherwise the plain body
/// is shown instead.
bool withinMarkupBudget(String html) {
  if (html.length > _maxBytes || _utf8Length(html) > _maxBytes) return false;
  var markup = 0;
  for (var i = 0; i < html.length; i++) {
    if (html.codeUnitAt(i) == _lessThan && ++markup > _nestedMarkup) {
      return false;
    }
  }
  return markup <= _anyMarkup || _strictlyNested(html);
}

const _lessThan = 0x3C, _greaterThan = 0x3E, _slash = 0x2F;
const _bang = 0x21, _question = 0x3F, _equals = 0x3D;
const _doubleQuote = 0x22, _singleQuote = 0x27;

int _utf8Length(String text) {
  var bytes = 0;
  for (var i = 0; i < text.length; i++) {
    final unit = text.codeUnitAt(i);
    if (unit < 0x80) {
      bytes += 1;
    } else if (unit < 0x800) {
      bytes += 2;
    } else if (unit >= 0xD800 &&
        unit < 0xDC00 &&
        i + 1 < text.length &&
        text.codeUnitAt(i + 1) >= 0xDC00 &&
        text.codeUnitAt(i + 1) < 0xE000) {
      bytes += 4;
      i++;
    } else {
      bytes += 3;
    }
  }
  return bytes;
}

bool _isAsciiLetter(int unit) =>
    (unit >= 0x41 && unit <= 0x5A) || (unit >= 0x61 && unit <= 0x7A);

bool _isSpace(int unit) =>
    unit == 0x09 ||
    unit == 0x0A ||
    unit == 0x0C ||
    unit == 0x0D ||
    unit == 0x20;

String _asciiLowerCase(String text) => String.fromCharCodes([
  for (final unit in text.codeUnits)
    unit >= 0x41 && unit <= 0x5A ? unit + 0x20 : unit,
]);

bool _strictlyNested(String html) {
  final open = <String>[];
  var formatting = 0;
  var cursor = 0;
  while (true) {
    final lessThan = html.indexOf('<', cursor);
    if (lessThan < 0) return true;
    var i = lessThan + 1;
    final closing = i < html.length && html.codeUnitAt(i) == _slash;
    if (closing) i++;
    final next = i < html.length ? html.codeUnitAt(i) : -1;
    if (!_isAsciiLetter(next)) {
      // Comments, doctypes, bogus comments and `</>` are not modelled. Any
      // other '<' is text.
      if (closing || next == _bang || next == _question) return false;
      cursor = lessThan + 1;
      continue;
    }
    final start = i;
    while (i < html.length) {
      final unit = html.codeUnitAt(i);
      if (_isSpace(unit) || unit == _slash || unit == _greaterThan) break;
      i++;
    }
    final name = _asciiLowerCase(html.substring(start, i));
    final end = _tagEnd(html, i);
    // The parser drops a tag that the input ends inside.
    if (end < 0) return true;
    if (closing) {
      if (open.isEmpty || open.last != name) return false;
      open.removeLast();
      if (_formattingElements.contains(name)) formatting--;
    } else if (_refusedElements.contains(name)) {
      return false;
    } else if (!_voidElements.contains(name)) {
      open.add(name);
      if (open.length > _maxDepth) return false;
      if (_formattingElements.contains(name) && ++formatting > _maxFormatting) {
        return false;
      }
    }
    cursor = end;
  }
}

// Tokenizer states after a tag name. The self-closing and after-quoted-value
// states behave like the before-attribute-name state for finding the end.
const _beforeAttribute = 0,
    _attributeName = 1,
    _afterAttributeName = 2,
    _beforeValue = 3;
const _doubleQuoted = 4, _singleQuoted = 5, _unquoted = 6;

/// The index after the '>' that ends a tag whose name ends at [i], or -1 when
/// the input ends first.
int _tagEnd(String html, int i) {
  var state = _beforeAttribute;
  for (; i < html.length; i++) {
    final unit = html.codeUnitAt(i);
    switch (state) {
      case _beforeAttribute:
        if (unit == _greaterThan) return i + 1;
        if (!_isSpace(unit) && unit != _slash) state = _attributeName;
      case _attributeName:
        if (unit == _greaterThan) return i + 1;
        if (_isSpace(unit)) {
          state = _afterAttributeName;
        } else if (unit == _slash) {
          state = _beforeAttribute;
        } else if (unit == _equals) {
          state = _beforeValue;
        }
      case _afterAttributeName:
        if (unit == _greaterThan) return i + 1;
        if (unit == _slash) {
          state = _beforeAttribute;
        } else if (unit == _equals) {
          state = _beforeValue;
        } else if (!_isSpace(unit)) {
          state = _attributeName;
        }
      case _beforeValue:
        if (unit == _greaterThan) return i + 1;
        if (unit == _doubleQuote) {
          state = _doubleQuoted;
        } else if (unit == _singleQuote) {
          state = _singleQuoted;
        } else if (!_isSpace(unit)) {
          state = _unquoted;
        }
      case _doubleQuoted:
        if (unit == _doubleQuote) state = _beforeAttribute;
      case _singleQuoted:
        if (unit == _singleQuote) state = _beforeAttribute;
      case _unquoted:
        if (unit == _greaterThan) return i + 1;
        if (_isSpace(unit)) state = _beforeAttribute;
    }
  }
  return -1;
}
