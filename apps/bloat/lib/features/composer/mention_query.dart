import 'package:flutter/services.dart';

/// A completion only replaces the token immediately before a collapsed caret.
/// IME preedit, selected text, emails and existing complete IDs are untouched.
typedef MentionQuery = ({int start, int end, String query});

MentionQuery? mentionQuery(TextEditingValue value) {
  if (!value.selection.isValid ||
      !value.selection.isCollapsed ||
      value.composing.isValid && !value.composing.isCollapsed) {
    return null;
  }
  final end = value.selection.extentOffset;
  if (end > value.text.length) return null;
  final match = RegExp(r'(^|\s)@([^\s@:]*)$')
      .firstMatch(value.text.substring(0, end));
  if (match == null) return null;
  return (
    start: end - match.group(2)!.length - 1,
    end: end,
    query: match.group(2)!,
  );
}

TextEditingValue insertMention(
  TextEditingValue value,
  MentionQuery query,
  String id,
) {
  final suffix = value.text.substring(query.end);
  final separator =
      suffix.isEmpty || !RegExp(r'^[\s,.!?;:)\]}]').hasMatch(suffix) ? ' ' : '';
  final text = value.text.replaceRange(query.start, query.end, '$id$separator');
  return TextEditingValue(
    text: text,
    selection: TextSelection.collapsed(
      offset: query.start + id.length + separator.length,
    ),
  );
}
