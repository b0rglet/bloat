import Foundation

struct DesktopAction: Equatable {
  let scope: String
  let target: String
  let marker: String
  var wire: [String: String] { ["scope": scope, "target": target, "marker": marker] }
}

struct DesktopBadgeRequest: Equatable {
  let epoch: UInt64
  let revision: UInt64
}

// Main-thread state shared by notification submission and presentation checks.
// Identifiers have no account, protocol, or read-receipt meaning here.
final class NotificationGate {
  private(set) var epoch: UInt64 = 0
  private(set) var configuration: UInt64 = 0
  private(set) var scope: String?
  private(set) var bound = false
  private(set) var enabled = false
  private(set) var sound = true
  private(set) var badge = true
  private(set) var seen: [String]
  private(set) var actions: [DesktopAction] = []
  private var handled: [DesktopAction] = []
  private var viewed: [String] = []
  // Replacement identity is independent of routing/cleanup groups. Two cards
  // in one group may represent independently visible content.
  private var latest: [String: (target: String, marker: String, visibilityTarget: String)] = [:]
  private var suppressedTargets: Set<String> = []
  private var badgeRevision: UInt64 = 0

  init(seen: [String] = []) { self.seen = Array(seen.suffix(512)) }
  func configure(enabled: Bool, sound: Bool, badge: Bool) {
    epoch &+= 1
    configuration = epoch
    self.enabled = enabled; self.sound = sound; self.badge = badge
  }
  func bind(_ scope: String?) {
    epoch &+= 1; bound = true; self.scope = scope
    latest.removeAll(); viewed.removeAll(); suppressedTargets.removeAll()
    actions.removeAll { $0.scope != scope }
  }
  func updateView(targets: [String], focused: Bool) {
    suppressedTargets = Set(targets)
    updateFocus(focused)
  }
  func updateFocus(_ focused: Bool) {
    // A post observed in focused visible content stays suppressed even if
    // focus or the displayed targets change before an OS callback completes.
    if focused { latest = latest.filter { !suppressedTargets.contains($0.value.visibilityTarget) } }
  }
  private func key(_ scope: String, _ marker: String) -> String { scope + "|" + marker }
  func permitted(scope: String, target: String, marker: String, visibilityTarget: String? = nil, focused: Bool) -> Bool {
    enabled && self.scope == scope && !viewed.contains(key(scope, marker)) &&
      !(focused && suppressedTargets.contains(visibilityTarget ?? target))
  }
  func begin(scope: String, target: String, marker: String, identifier: String? = nil, visibilityTarget: String? = nil, configuration: UInt64, focused: Bool) -> UInt64? {
    updateFocus(focused)
    guard enabled, self.scope == scope, self.configuration == configuration else { return nil }
    let id = key(scope, marker)
    guard !seen.contains(id), !viewed.contains(id) else { return nil }
    seen.append(id); seen = Array(seen.suffix(512))
    guard permitted(scope: scope, target: target, marker: marker, visibilityTarget: visibilityTarget, focused: focused) else { return nil }
    latest[identifier ?? target] = (target, marker, visibilityTarget ?? target)
    return epoch
  }
  func current(epoch: UInt64, scope: String, target: String, marker: String, identifier: String? = nil, focused: Bool) -> Bool {
    updateFocus(focused)
    let value = latest[identifier ?? target]
    return self.epoch == epoch && value?.target == target && value?.marker == marker && permitted(scope: scope, target: target, marker: marker, visibilityTarget: value?.visibilityTarget, focused: focused)
  }
  func markViewed(_ markers: [String]) {
    guard let scope = scope else { return }
    // A cleared in-flight post must stay invalid after viewed history eviction.
    let marked = Set(markers)
    latest = latest.filter { !marked.contains($0.value.marker) }
    for marker in markers {
      let id = key(scope, marker)
      if !viewed.contains(id) { viewed.append(id) }
    }
    viewed = Array(viewed.suffix(1000))
  }
  func canRemove(identifier: String, markers: Set<String>) -> Bool { latest[identifier].map { markers.contains($0.marker) } ?? true }
  func forget(target: String) { latest = latest.filter { $0.value.target != target } }
  func clear() { epoch &+= 1; actions.removeAll(); latest.removeAll() }
  func beginBadgeUpdate() -> DesktopBadgeRequest {
    badgeRevision &+= 1
    return DesktopBadgeRequest(epoch: epoch, revision: badgeRevision)
  }
  func currentBadgeUpdate(_ request: DesktopBadgeRequest) -> Bool {
    request.epoch == epoch && request.revision == badgeRevision
  }
  @discardableResult func enqueue(_ action: DesktopAction) -> Bool {
    // Unbound startup can receive an OS action before Dart restores its scope.
    guard !action.scope.isEmpty, !action.target.isEmpty,
      !bound || scope == action.scope,
      !handled.contains(action) else { return false }
    handled.append(action); handled = Array(handled.suffix(64))
    actions.append(action); actions = Array(actions.suffix(32))
    return true
  }
  func takeActions() -> [[String: String]] {
    let result = actions.map(\.wire); actions.removeAll(); return result
  }
}
