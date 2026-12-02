import AppKit

// Uses the system spell checker. Learning is not exercised: it would write to
// the user's dictionary, which every app shares.
@main struct SpellingTests {
  static func ranges(_ spelling: DesktopSpelling, _ text: String) -> [Int] {
    var result: [Int]?
    spelling.check(text) { result = $0 }
    let deadline = Date().addingTimeInterval(20)
    while result == nil && Date() < deadline {
      RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05))
    }
    return result!
  }

  static func main() {
    NSApplication.shared.setActivationPolicy(.prohibited)
    let spelling = DesktopSpelling()
    // UTF-16 offsets: the waving hand and its skin tone take four code units.
    let text = "👋🏽 Ths is a tset of the checker"
    let found = ranges(spelling, text)
    precondition(found == [5, 8, 14, 18], "\(found)")
    precondition(ranges(spelling, "") == [])
    precondition(ranges(spelling, "see https://matrix.org/docs and @river:matrix.org") == [])

    let guesses = spelling.guesses(text, start: 14, end: 18)!
    precondition(guesses.contains("test"), "\(guesses)")
    precondition(spelling.guesses(text, start: 14, end: 99) == nil)
    precondition(spelling.guesses(text, start: 18, end: 14) == nil)
    precondition(spelling.guesses(text, start: -1, end: 4) == nil)

    // Ignoring lasts for this document only.
    spelling.ignore("tset")
    precondition(ranges(spelling, text) == [5, 8])
    let other = DesktopSpelling()
    precondition(ranges(other, text) == [5, 8, 14, 18])
    other.close()

    precondition(DesktopSpelling.isWord("tset"))
    precondition(!DesktopSpelling.isWord(""))
    precondition(!DesktopSpelling.isWord("two words"))
    precondition(!DesktopSpelling.isWord("line\n"))

    spelling.close()
    precondition(ranges(spelling, text) == [])
    precondition(spelling.guesses(text, start: 5, end: 8) == nil)
    spelling.close()
    print("Spelling: system ranges, guesses and per-document ignores passed.")
  }
}
