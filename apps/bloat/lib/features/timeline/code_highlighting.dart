import 'dart:async';
import 'dart:collection';
import 'dart:isolate';

import 'package:re_highlight/languages/bash.dart';
import 'package:re_highlight/languages/c.dart';
import 'package:re_highlight/languages/cpp.dart';
import 'package:re_highlight/languages/csharp.dart';
import 'package:re_highlight/languages/css.dart';
import 'package:re_highlight/languages/dart.dart';
import 'package:re_highlight/languages/diff.dart';
import 'package:re_highlight/languages/go.dart';
import 'package:re_highlight/languages/ini.dart';
import 'package:re_highlight/languages/java.dart';
import 'package:re_highlight/languages/javascript.dart';
import 'package:re_highlight/languages/json.dart';
import 'package:re_highlight/languages/kotlin.dart';
import 'package:re_highlight/languages/markdown.dart';
import 'package:re_highlight/languages/php.dart';
import 'package:re_highlight/languages/python.dart';
import 'package:re_highlight/languages/ruby.dart';
import 'package:re_highlight/languages/rust.dart';
import 'package:re_highlight/languages/sql.dart';
import 'package:re_highlight/languages/swift.dart';
import 'package:re_highlight/languages/typescript.dart';
import 'package:re_highlight/languages/xml.dart';
import 'package:re_highlight/languages/yaml.dart';
import 'package:re_highlight/re_highlight.dart';

const codeLanguages = <String, String>{
  'auto': 'Auto',
  'plaintext': 'Plain text',
  'bash': 'Shell',
  'c': 'C',
  'cpp': 'C++',
  'csharp': 'C#',
  'css': 'CSS',
  'dart': 'Dart',
  'diff': 'Diff',
  'go': 'Go',
  'xml': 'HTML / XML',
  'ini': 'INI / TOML',
  'java': 'Java',
  'javascript': 'JavaScript',
  'json': 'JSON',
  'kotlin': 'Kotlin',
  'markdown': 'Markdown',
  'php': 'PHP',
  'python': 'Python',
  'ruby': 'Ruby',
  'rust': 'Rust',
  'sql': 'SQL',
  'swift': 'Swift',
  'typescript': 'TypeScript',
  'yaml': 'YAML',
};

String codeLanguage(String? hint) {
  if (hint == null || hint.isEmpty) return 'auto';
  final name = hint.toLowerCase();
  return switch (name) {
    'js' || 'jsx' => 'javascript',
    'ts' || 'tsx' => 'typescript',
    'sh' || 'shell' || 'zsh' => 'bash',
    'py' => 'python',
    'rs' => 'rust',
    'c++' => 'cpp',
    'c#' || 'cs' => 'csharp',
    'html' => 'xml',
    'toml' => 'ini',
    'yml' => 'yaml',
    'md' => 'markdown',
    'kt' => 'kotlin',
    'rb' => 'ruby',
    _ => codeLanguages.containsKey(name) ? name : 'plaintext',
  };
}

typedef CodeToken = ({String text, String? scope});
typedef CodeHighlight = ({String? language, List<CodeToken> tokens});

/// One cancellable, bounded job. Grammars use regular expressions on untrusted
/// messages: run away from the UI isolate, and kill work that exceeds its budget.
/// The queue bounds concurrency and holds no results after the widget releases it.
class CodeHighlightJob {
  CodeHighlightJob(String code, String language)
    : _code = code,
      _language = language {
    if (code.isEmpty ||
        code.length > 16000 ||
        language == 'plaintext' ||
        _pending.length >= 32) {
      _done.complete(null);
    } else {
      _pending.add(this);
      _drain();
    }
  }

  static final _pending = Queue<CodeHighlightJob>();
  static var _running = 0;
  final String _code, _language;
  final _done = Completer<CodeHighlight?>();
  final _cancelled = Completer<void>();
  Isolate? _worker;
  Future<CodeHighlight?> get result => _done.future;

  void cancel() {
    if (_cancelled.isCompleted) return;
    _cancelled.complete();
    _pending.remove(this);
    _worker?.kill(priority: Isolate.immediate);
    if (!_done.isCompleted) _done.complete(null);
  }

  static void _drain() {
    while (_running < 2 && _pending.isNotEmpty) {
      final job = _pending.removeFirst();
      _running++;
      unawaited(
        job._run().whenComplete(() {
          _running--;
          _drain();
        }),
      );
    }
  }

  Future<void> _run() async {
    final reply = ReceivePort();
    try {
      _worker = await Isolate.spawn(_highlight, (
        reply.sendPort,
        _code,
        _language,
      ));
      if (_cancelled.isCompleted) return;
      final value = await Future.any<Object?>([
        reply.first,
        _cancelled.future.then((_) => null),
      ]).timeout(const Duration(milliseconds: 1500), onTimeout: () => null);
      if (!_done.isCompleted) _done.complete(value as CodeHighlight?);
    } catch (_) {
      if (!_done.isCompleted) _done.complete(null);
    } finally {
      _worker?.kill(priority: Isolate.immediate);
      _worker = null;
      reply.close();
    }
  }
}

void _highlight((SendPort, String, String) request) {
  final (reply, code, language) = request;
  try {
    final engine = Highlight()
      ..registerLanguages({
        'bash': langBash,
        'c': langC,
        'cpp': langCpp,
        'csharp': langCsharp,
        'css': langCss,
        'dart': langDart,
        'diff': langDiff,
        'go': langGo,
        'ini': langIni,
        'java': langJava,
        'javascript': langJavascript,
        'json': langJson,
        'kotlin': langKotlin,
        'markdown': langMarkdown,
        'php': langPhp,
        'python': langPython,
        'ruby': langRuby,
        'rust': langRust,
        'sql': langSql,
        'swift': langSwift,
        'typescript': langTypescript,
        'xml': langXml,
        'yaml': langYaml,
      });
    final result = language == 'auto'
        ? engine.highlightAuto(code, [
            'dart',
            'json',
            'javascript',
            'python',
            'bash',
            'sql',
            'xml',
            'rust',
          ])
        : engine.highlight(
            code: code,
            language: language,
            ignoreIllegals: true,
          );
    final renderer = _Tokens();
    result.render(renderer);
    final tokens = _codeDetails(code, result.language, renderer.tokens);
    // Tokenization must never alter what is displayed or copied.
    reply.send(
      tokens.map((t) => t.text).join() == code
          ? (language: result.language, tokens: tokens)
          : null,
    );
  } catch (_) {
    reply.send(null);
  }
}

// Highlight.js deliberately leaves many ordinary identifiers unscoped. Refine
// only its code regions, never scan through a string, comment, regexp or markup
// region. These are lexical hints (calls, member access, conventional type names),
// not semantic claims about a snippet that may be incomplete or invalid.
const _identifierLanguages = {
  'c',
  'cpp',
  'csharp',
  'dart',
  'go',
  'java',
  'javascript',
  'kotlin',
  'php',
  'python',
  'ruby',
  'rust',
  'swift',
  'typescript',
};
final _codeLexemes = RegExp(
  r'[\p{L}_$][\p{L}\p{M}\p{N}_$]*|[-+*/%=!<>&|^~?]+',
  unicode: true,
);
final _upperConstant = RegExp(r'^[A-Z][A-Z0-9_]+$');
final _upperType = RegExp(r'^_?[A-Z]');
const _literalNames = {
  'true',
  'false',
  'null',
  'nil',
  'undefined',
  'True',
  'False',
  'None',
};

List<CodeToken> _codeDetails(
  String code,
  String? language,
  List<CodeToken> tokens,
) {
  if (!_identifierLanguages.contains(language)) return tokens;
  final output = <CodeToken>[];
  var offset = 0;
  for (final token in tokens) {
    var scope = token.scope;
    if (scope == 'keyword' && _literalNames.contains(token.text)) {
      scope = 'literal';
    }
    if (scope == 'built_in' &&
        (_upperType.hasMatch(token.text) ||
            (language == 'dart' &&
                const {
                  'bool',
                  'double',
                  'int',
                  'num',
                  'dynamic',
                }.contains(token.text)))) {
      scope = 'type';
    }
    if (scope != null && scope != 'params') {
      output.add((text: token.text, scope: scope));
      offset += token.text.length;
      continue;
    }
    var end = 0;
    for (final match in _codeLexemes.allMatches(token.text)) {
      if (match.start > end) {
        output.add((text: token.text.substring(end, match.start), scope: null));
      }
      final word = match.group(0)!;
      var after = offset + match.end;
      while (after < code.length && _space(code.codeUnitAt(after))) {
        after++;
      }
      var before = offset + match.start - 1;
      while (before >= 0 && _space(code.codeUnitAt(before))) {
        before--;
      }
      final next = after < code.length ? code[after] : '';
      final member = before >= 0 && code[before] == '.';
      final operator = '-+*/%=!<>&|^~?'.contains(word[0]);
      final call = next == '(' || (language == 'rust' && next == '!');
      final property =
          member ||
          (next == ':' && (after + 1 >= code.length || code[after + 1] != ':'));
      output.add((
        text: word,
        scope: operator
            ? 'operator'
            : _upperConstant.hasMatch(word)
            ? 'variable.constant'
            : _upperType.hasMatch(word)
            ? 'type'
            : call
            ? 'title.function.invoke'
            : property
            ? 'property'
            : 'variable',
      ));
      end = match.end;
    }
    if (end < token.text.length) {
      output.add((text: token.text.substring(end), scope: null));
    }
    offset += token.text.length;
  }
  return output;
}

bool _space(int character) =>
    character == 32 || (character >= 9 && character <= 13);

class _Tokens implements HighlightRenderer {
  final tokens = <CodeToken>[];
  final _scopes = <String?>[];
  @override
  void addText(String text) {
    if (text.isNotEmpty) tokens.add((text: text, scope: _scopes.lastOrNull));
  }

  @override
  void openNode(DataNode node) => _scopes.add(node.scope ?? _scopes.lastOrNull);
  @override
  void closeNode(DataNode node) => _scopes.removeLast();
}
