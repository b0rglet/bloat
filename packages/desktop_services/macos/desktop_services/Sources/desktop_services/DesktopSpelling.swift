import AppKit

/// The system spell checker for text that AppKit's text views do not draw.
/// Ranges are UTF-16 offsets, as in Dart strings. Checking runs in the
/// background; guesses are much slower, so they are asked for one word at a
/// time. Words ignored here last until [close]; learned words go to the user's
/// dictionary, which every app shares.
final class DesktopSpelling {
  private let checker: NSSpellChecker
  private let tag: Int
  private var closed = false

  init(checker: NSSpellChecker = .shared) {
    self.checker = checker
    tag = NSSpellChecker.uniqueSpellDocumentTag()
  }

  /// Misspelled ranges of [text] as flat start and end offsets, delivered on
  /// the main queue.
  func check(_ text: String, completion: @escaping ([Int]) -> Void) {
    let length = (text as NSString).length
    guard !closed, length > 0 else { completion([]); return }
    checker.requestChecking(of: text, range: NSRange(location: 0, length: length),
      types: NSTextCheckingResult.CheckingType.spelling.rawValue, options: nil,
      inSpellDocumentWithTag: tag) { _, results, _, _ in
      let ranges = results.filter { $0.resultType == .spelling }
        .flatMap { [$0.range.location, $0.range.location + $0.range.length] }
      DispatchQueue.main.async { completion(ranges) }
    }
  }

  /// Corrections for the word at [start, end) of [text], best first, or nil
  /// when that range is not inside the text.
  func guesses(_ text: String, start: Int, end: Int) -> [String]? {
    guard !closed, start >= 0, start < end, end <= (text as NSString).length else { return nil }
    return checker.guesses(forWordRange: NSRange(location: start, length: end - start), in: text,
      language: nil, inSpellDocumentWithTag: tag) ?? []
  }

  func ignore(_ word: String) {
    guard !closed else { return }
    checker.ignoreWord(word, inSpellDocumentWithTag: tag)
  }

  func learn(_ word: String) { checker.learnWord(word) }

  /// One word without surrounding space, as the spell checker reports it.
  static func isWord(_ word: String) -> Bool {
    !word.isEmpty && word.count <= 256 && word.rangeOfCharacter(from: .whitespacesAndNewlines) == nil
  }

  func close() {
    guard !closed else { return }
    closed = true
    checker.closeSpellDocument(withTag: tag)
  }
}
