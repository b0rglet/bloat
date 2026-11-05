import Foundation
import CoreFoundation

/// Caller-owned opaque destination identity, captured before any background read.
struct DesktopDropContext: Equatable {
  let context: String
  let epoch: Int64
  var wire: [String: Any] { ["context": context, "epoch": NSNumber(value: epoch)] }
  static func decode(_ value: [String: Any]) -> DesktopDropContext? {
    guard let context = value["context"] as? String, !context.isEmpty,
      let number = value["epoch"] as? NSNumber,
      CFGetTypeID(number) != CFBooleanGetTypeID(),
      let epoch = Int64(number.stringValue), epoch >= 0 else { return nil }
    return DesktopDropContext(context: context, epoch: epoch)
  }
}

final class DesktopDropGate {
  private(set) var current: DesktopDropContext?
  func bind(_ context: DesktopDropContext?) { current = context }
  func accepts(_ context: DesktopDropContext) -> Bool { current == context }
}
