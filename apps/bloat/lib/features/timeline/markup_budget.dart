// Formatted bodies reach the HTML parser only within this budget. The parser
// re-creates every open formatting element (b, a, code, ...) in each block
// that follows it, copying its attributes, and the sanitizer and renderers
// recurse over the tree, so the work depends on the structure of the markup,
// not on its length.
//
// The rule: at most 64,000 UTF-8 bytes, at most 32 attributes in any tag, no
// element that switches the tokenizer or the insertion mode (raw text, RCDATA,
// plaintext, SVG and MathML, template, select), and either
//  * at most 128 '<' characters of any kind, or
//  * at most 2,048 '<' characters in strictly nested markup with at most 64
//    open elements, of which at most 8 are formatting elements.
//
// Tags, comments, doctypes and bogus comments are found exactly as the HTML
// tokenizer finds them, including quoted attribute values that contain '<' or
// '>', so no tag can hide its attributes from the scanner. The tokenizer reads
// every attribute of a tag, also of a tag the input ends inside, and the
// parser copies all of them into each re-created element.
//
// Strictly nested markup has no comments, doctypes or processing
// instructions, no button inside a button, and every end tag closes the most
// recently opened element that is still open. The scanner applies the parser's
// implied end tags only where the parser certainly applies them, and pops no
// formatting element doing so: a start tag li, dd or dt, p, td or th closes an
// element of the same kind on top of the stack, and tr also closes the cells
// on top. While no table is open, the end tag of a ul, ol or dl element first
// closes the li, dd, dt, p, td, th and tr elements above its element: outside
// tables the parser closes those lists only for end tags that the scanner
// handles the same way or refuses, and a nested button, which would close
// them, is refused. Other end tags never close implied elements, because the
// parser may already have closed or ignored their element (a li start tag
// closes an open p, a heading start tag closes a heading, and table parts are
// ignored outside a table), and popping the elements above it would let the
// parser keep more open elements than the scanner. The parser then never
// holds more open elements than the scanner (apart from table sections it
// implies), and its list of active formatting elements never exceeds the
// scanner's count. Each re-creation therefore adds at most 8 nodes of at most
// 32 attributes, once per tag at most.
//
// The same rule is implemented in Rust in
// packages/bloat_matrix/rust/vendor/matrix-sdk-ui/src/lib.rs
// (markup_within_budget). Keep both exactly equivalent: the same limits, the
// same tokenization (ASCII letters start a tag name, tag names compare ASCII
// case-insensitively) and the same void, formatting, implied-end and refused
// element lists.

const _maxBytes = 64000;
const _anyMarkup = 128;
const _nestedMarkup = 2048;
const _maxDepth = 64;
const _maxFormatting = 8;
const _maxAttributes = 32;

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

/// Elements that an end tag of an enclosing element closes implicitly.
const _impliedEndElements = {'dd', 'dt', 'li', 'p', 'td', 'th', 'tr'};

/// End tags that first close the implied-end elements above their element,
/// while no table is open. Every other end tag requires its element on top.
const _closesImplied = {'dl', 'ol', 'ul'};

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
  return _scanMarkup(html, strict: markup > _anyMarkup);
}

const _lessThan = 0x3C, _greaterThan = 0x3E, _slash = 0x2F;
const _bang = 0x21, _question = 0x3F, _equals = 0x3D, _dash = 0x2D;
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

/// Scans every tag as the tokenizer does. With [strict], also requires
/// strictly nested markup within the depth and formatting limits.
bool _scanMarkup(String html, {required bool strict}) {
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
      if (!closing && next != _bang && next != _question) {
        // Any other '<' is text, as is "</" at the end of the input.
        cursor = lessThan + 1;
        continue;
      }
      if (closing && next < 0) return true;
      // Comments, doctypes, bogus comments and `</>` are not modelled in
      // strictly nested markup. Elsewhere they are skipped as the tokenizer
      // skips them; nothing in them is a tag.
      if (strict) return false;
      final int end;
      if (html.startsWith('<!--', lessThan)) {
        end = _commentEnd(html, lessThan + 4);
      } else {
        // A doctype, a bogus comment and `</>` end at the next '>', even
        // inside quotes.
        final greaterThan = html.indexOf('>', i);
        end = greaterThan < 0 ? -1 : greaterThan + 1;
      }
      if (end < 0) return true;
      cursor = end;
      continue;
    }
    final start = i;
    while (i < html.length) {
      final unit = html.codeUnitAt(i);
      if (_isSpace(unit) || unit == _slash || unit == _greaterThan) break;
      i++;
    }
    final name = _asciiLowerCase(html.substring(start, i));
    final (end, attributes) = _tagEnd(html, i);
    if (attributes > _maxAttributes) return false;
    // The parser drops a tag that the input ends inside.
    if (end < 0) return true;
    if (!closing && _refusedElements.contains(name)) return false;
    cursor = end;
    if (!strict) continue;
    if (closing) {
      if (_closesImplied.contains(name) &&
          open.contains(name) &&
          !open.contains('table')) {
        while (open.isNotEmpty &&
            open.last != name &&
            _impliedEndElements.contains(open.last)) {
          open.removeLast();
        }
      }
      if (open.isEmpty || open.last != name) return false;
      open.removeLast();
      if (_formattingElements.contains(name)) formatting--;
    } else if (!_voidElements.contains(name)) {
      // The parser closes an open button, and everything above it, for a
      // nested button start tag.
      if (name == 'button' && open.contains('button')) return false;
      _closeImplied(open, name);
      open.add(name);
      if (open.length > _maxDepth) return false;
      if (_formattingElements.contains(name) && ++formatting > _maxFormatting) {
        return false;
      }
    }
  }
}

/// Pops the elements that the start tag [name] certainly closes: an element
/// of the same kind on top of the stack, and for a row the cells above it.
void _closeImplied(List<String> open, String name) {
  bool topIs(Set<String> names) => open.isNotEmpty && names.contains(open.last);
  final Set<String> closes;
  switch (name) {
    case 'li':
      closes = const {'li'};
    case 'dd' || 'dt':
      closes = const {'dd', 'dt'};
    case 'p':
      closes = const {'p'};
    case 'td' || 'th':
      closes = const {'td', 'th'};
    case 'tr':
      if (topIs(const {'td', 'th'})) open.removeLast();
      closes = const {'tr'};
    default:
      return;
  }
  if (topIs(closes)) open.removeLast();
}

// Tokenizer comment states.
const _commentStart = 0,
    _commentStartDash = 1,
    _comment = 2,
    _commentEndDash = 3,
    _commentEndState = 4,
    _commentEndBang = 5;

/// The index after the '>' that ends a comment whose "<!--" ends at [i], or
/// -1 when the input ends first. Follows the tokenizer's comment states.
int _commentEnd(String html, int i) {
  int inComment(int unit) => unit == _dash ? _commentEndDash : _comment;
  var state = _commentStart;
  for (; i < html.length; i++) {
    final unit = html.codeUnitAt(i);
    switch (state) {
      case _commentStart:
        if (unit == _greaterThan) return i + 1;
        state = unit == _dash ? _commentStartDash : _comment;
      case _commentStartDash:
        if (unit == _greaterThan) return i + 1;
        state = unit == _dash ? _commentEndState : _comment;
      case _comment:
        state = inComment(unit);
      case _commentEndDash:
        state = unit == _dash ? _commentEndState : _comment;
      case _commentEndState:
        if (unit == _greaterThan) return i + 1;
        if (unit == _bang) {
          state = _commentEndBang;
        } else if (unit != _dash) {
          state = _comment;
        }
      case _commentEndBang:
        if (unit == _greaterThan) return i + 1;
        state = unit == _dash ? _commentEndDash : _comment;
    }
  }
  return -1;
}

// Tokenizer states after a tag name. The self-closing and after-quoted-value
// states behave like the before-attribute-name state for finding the end.
const _beforeAttribute = 0,
    _attributeName = 1,
    _afterAttributeName = 2,
    _beforeValue = 3;
const _doubleQuoted = 4, _singleQuoted = 5, _unquoted = 6;

/// The index after the '>' that ends a tag whose name ends at [i] (or -1 when
/// the input ends first), and the number of attributes the tokenizer reads in
/// it.
(int, int) _tagEnd(String html, int i) {
  var state = _beforeAttribute;
  var attributes = 0;
  for (; i < html.length; i++) {
    final unit = html.codeUnitAt(i);
    switch (state) {
      case _beforeAttribute:
        if (unit == _greaterThan) return (i + 1, attributes);
        if (!_isSpace(unit) && unit != _slash) {
          attributes++;
          state = _attributeName;
        }
      case _attributeName:
        if (unit == _greaterThan) return (i + 1, attributes);
        if (_isSpace(unit)) {
          state = _afterAttributeName;
        } else if (unit == _slash) {
          state = _beforeAttribute;
        } else if (unit == _equals) {
          state = _beforeValue;
        }
      case _afterAttributeName:
        if (unit == _greaterThan) return (i + 1, attributes);
        if (unit == _slash) {
          state = _beforeAttribute;
        } else if (unit == _equals) {
          state = _beforeValue;
        } else if (!_isSpace(unit)) {
          attributes++;
          state = _attributeName;
        }
      case _beforeValue:
        if (unit == _greaterThan) return (i + 1, attributes);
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
        if (unit == _greaterThan) return (i + 1, attributes);
        if (_isSpace(unit)) state = _beforeAttribute;
    }
  }
  return (-1, attributes);
}
