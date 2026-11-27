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

// Versioned property-list pairs keep arbitrary opaque strings independent.
// Legacy delimiter keys can be recovered only when their split is unambiguous.
struct NotificationSeenHistory {
  let defaults: UserDefaults
  let namespace: String
  private var key: String { namespace + ".seen.v2" }
  private var legacyKey: String { namespace + ".seen" }

  static func bounded(_ pairs: [[String]]) -> [[String]] {
    Array(pairs.filter { $0.count == 2 }.suffix(512))
  }
  func load() -> [[String]] {
    if let stored = defaults.object(forKey: key) {
      return Self.bounded((stored as? [Any] ?? []).compactMap { $0 as? [String] })
    }
    let legacy = defaults.stringArray(forKey: legacyKey) ?? []
    let pairs = Self.bounded(legacy.map { $0.components(separatedBy: "|") })
    save(pairs)
    defaults.removeObject(forKey: legacyKey)
    return pairs
  }
  func save(_ pairs: [[String]]) { defaults.set(Self.bounded(pairs), forKey: key) }
}

// Main-thread state shared by notification submission and presentation checks.
// Identifiers have no account, protocol, or read-receipt meaning here.
final class NotificationGate {
  private(set) var epoch: UInt64 = 0
  private(set) var configuration: UInt64 = 0
  private(set) var scopes: Set<String> = []
  var scope: String? { scopes.count == 1 ? scopes.first : nil }
  private(set) var bound = false
  private(set) var enabled = false
  private(set) var sound = true
  private(set) var badge = true
  private(set) var seen: [[String]]
  private(set) var actions: [DesktopAction] = []
  private var handled: [DesktopAction] = []
  private var viewed: [[String]] = []
  private struct ScopeConfiguration {
    let revision: UInt64
    let enabled: Bool
    let sound: Bool
  }
  private var scoped: [String: ScopeConfiguration] = [:]
  private var revision: UInt64 = 0
  // Replacement identity is independent of routing/cleanup groups.
  private var latest: [String: (scope: String, target: String, marker: String, visibilityTarget: String, requestIdentifier: String)] = [:]
  private var suppressedTargets: [String: Set<String>] = [:]
  private var badgeRevision: UInt64 = 0

  init(seen: [[String]] = []) { self.seen = NotificationSeenHistory.bounded(seen) }
  func configure(enabled: Bool, sound: Bool, badge: Bool) {
    epoch &+= 1
    configuration = epoch
    self.enabled = enabled; self.sound = sound; self.badge = badge
  }
  func configureScope(_ scope: String, enabled: Bool, sound: Bool) -> UInt64 {
    revision &+= 1
    scoped[scope] = ScopeConfiguration(revision: revision, enabled: enabled, sound: sound)
    latest = latest.filter { $0.value.scope != scope }
    return revision
  }
  func allowsSound(_ scope: String) -> Bool { sound && (scoped[scope]?.sound ?? true) }
  func bind(_ scope: String?) {
    epoch &+= 1
    scoped.removeAll(); latest.removeAll(); viewed.removeAll(); suppressedTargets.removeAll()
    bindScopes(scope.map { [$0] } ?? [])
  }
  func bindScopes(_ scopes: Set<String>) {
    let retired = self.scopes.subtracting(scopes)
    seen.removeAll { marker in marker.first.map(scopes.contains) != true }
    viewed.removeAll { $0.first.map(retired.contains) == true }
    handled.removeAll { retired.contains($0.scope) }
    bound = true; self.scopes = scopes
    latest = latest.filter { scopes.contains($0.value.scope) }
    scoped = scoped.filter { scopes.contains($0.key) }
    suppressedTargets = suppressedTargets.filter { scopes.contains($0.key) }
    actions.removeAll { !scopes.contains($0.scope) }
    badgeRevision &+= 1
  }
  func updateView(targets: [String], focused: Bool, scope: String? = nil) {
    guard let owner = scope ?? self.scope, scopes.contains(owner) else { return }
    suppressedTargets[owner] = Set(targets)
    updateFocus(focused)
  }
  func updateFocus(_ focused: Bool) {
    // Visible focused content remains suppressed after a later focus change.
    if focused { latest = latest.filter { !(suppressedTargets[$0.value.scope]?.contains($0.value.visibilityTarget) ?? false) } }
  }
  private func key(_ scope: String, _ marker: String) -> [String] { [scope, marker] }
  func permitted(scope: String, target: String, marker: String, visibilityTarget: String? = nil, focused: Bool) -> Bool {
    enabled && scopes.contains(scope) && (scoped[scope]?.enabled ?? true) && !viewed.contains(key(scope, marker)) &&
      !(focused && (suppressedTargets[scope]?.contains(visibilityTarget ?? target) ?? false))
  }
  func begin(scope: String, target: String, marker: String, identifier: String? = nil, requestIdentifier: String? = nil, visibilityTarget: String? = nil, configuration: UInt64, focused: Bool) -> UInt64? {
    updateFocus(focused)
    guard enabled, scopes.contains(scope), (scoped[scope]?.revision ?? self.configuration) == configuration else { return nil }
    let id = key(scope, marker)
    guard !seen.contains(id), !viewed.contains(id) else { return nil }
    seen.append(id); seen = Array(seen.suffix(512))
    guard permitted(scope: scope, target: target, marker: marker, visibilityTarget: visibilityTarget, focused: focused) else { return nil }
    latest[identifier ?? target] = (scope, target, marker, visibilityTarget ?? target, requestIdentifier ?? identifier ?? target)
    return epoch
  }
  func current(epoch: UInt64, scope: String, target: String, marker: String, identifier: String? = nil, requestIdentifier: String? = nil, focused: Bool) -> Bool {
    updateFocus(focused)
    let value = latest[identifier ?? target]
    return self.epoch == epoch && value?.scope == scope && value?.target == target && value?.marker == marker && value?.requestIdentifier == (requestIdentifier ?? identifier ?? target) && permitted(scope: scope, target: target, marker: marker, visibilityTarget: value?.visibilityTarget, focused: focused)
  }
  func markViewed(_ markers: [String], scope: String? = nil) {
    guard let owner = scope ?? self.scope, scopes.contains(owner) else { return }
    let marked = Set(markers)
    latest = latest.filter { $0.value.scope != owner || !marked.contains($0.value.marker) }
    for marker in markers {
      let id = key(owner, marker)
      if !viewed.contains(id) { viewed.append(id) }
    }
    viewed = Array(viewed.suffix(1000))
  }
  // The logical replacement identifier is stable, but each OS submission has
  // a unique request identifier. An old enumeration can remove its exact card
  // without removing a replacement or retaining an old preview when that
  // replacement fails. OS removal has no completion/ordering guarantee.
  func retains(identifier: String, requestIdentifier: String) -> Bool {
    latest[identifier]?.requestIdentifier == requestIdentifier
  }
  func removalFilter(scope: String, target: String, markers: Set<String>?) -> (DesktopAction, String, String) -> Bool {
    // OS enumeration may finish after suspension or reconfiguration. Cleanup
    // still owns the matching old physical requests; only a currently retained
    // replacement must survive, regardless of configuration epoch changes.
    { action, identifier, requestIdentifier in
      action.scope == scope && action.target == target &&
        (markers?.contains(action.marker) ?? true) &&
        !self.retains(identifier: identifier, requestIdentifier: requestIdentifier)
    }
  }
  func forget(target: String, scope: String? = nil) {
    guard let owner = scope ?? self.scope else { return }
    latest = latest.filter { $0.value.scope != owner || $0.value.target != target }
  }
  func clearScope(_ scope: String) {
    latest = latest.filter { $0.value.scope != scope }
    actions.removeAll { $0.scope == scope }
  }
  func clear() { epoch &+= 1; actions.removeAll(); latest.removeAll() }
  func beginBadgeUpdate() -> DesktopBadgeRequest {
    badgeRevision &+= 1
    return DesktopBadgeRequest(epoch: epoch, revision: badgeRevision)
  }
  func currentBadgeUpdate(_ request: DesktopBadgeRequest) -> Bool {
    request.epoch == epoch && request.revision == badgeRevision
  }
  @discardableResult func enqueue(_ action: DesktopAction) -> Bool {
    guard !action.scope.isEmpty, !action.target.isEmpty,
      !bound || scopes.contains(action.scope), !handled.contains(action) else { return false }
    handled.append(action); handled = Array(handled.suffix(64))
    actions.append(action); actions = Array(actions.suffix(32))
    return true
  }
  func takeActions() -> [[String: String]] {
    let result = actions.map(\.wire); actions.removeAll(); return result
  }
}
