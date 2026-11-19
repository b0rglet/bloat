import 'package:flutter/services.dart';

enum MessageFormat { bold, italic, code, codeBlock, quote }

/// Inserts visible Markdown while preserving the selected text and IME state.
TextEditingValue formatMessageSelection(
  TextEditingValue value,
  MessageFormat format,
) {
  if (value.composing.isValid && !value.composing.isCollapsed) return value;
  final selection = value.selection.isValid
      ? value.selection
      : TextSelection.collapsed(offset: value.text.length);
  final start = selection.start.clamp(0, value.text.length);
  final end = selection.end.clamp(start, value.text.length);
  final selected = value.text.substring(start, end);
  final longestRun = RegExp(r'`+')
      .allMatches(selected)
      .fold<int>(
        0,
        (longest, match) => match.end - match.start > longest
            ? match.end - match.start
            : longest,
      );
  final inlineFence = '`' * (longestRun + 1);
  final blockFence = '`' * (longestRun < 3 ? 3 : longestRun + 1);
  final (opening, closing) = switch (format) {
    MessageFormat.bold => ('**', '**'),
    MessageFormat.italic => ('*', '*'),
    MessageFormat.code => (
      longestRun > 0 ? '$inlineFence ' : inlineFence,
      longestRun > 0 ? ' $inlineFence' : inlineFence,
    ),
    MessageFormat.codeBlock => ('$blockFence\n', '\n$blockFence'),
    MessageFormat.quote => ('> ', ''),
  };
  final block =
      format == MessageFormat.codeBlock || format == MessageFormat.quote;
  final before = block && start > 0 && value.text[start - 1] != '\n'
      ? '\n'
      : '';
  final after = block && end < value.text.length && value.text[end] != '\n'
      ? '\n'
      : '';
  final inner = format == MessageFormat.quote
      ? selected.replaceAll('\n', '\n> ')
      : selected;
  final replacement = '$before$opening$inner$closing$after';
  return TextEditingValue(
    text: value.text.replaceRange(start, end, replacement),
    selection: TextSelection(
      baseOffset: start + before.length + opening.length,
      extentOffset: start + before.length + opening.length + inner.length,
    ),
  );
}
