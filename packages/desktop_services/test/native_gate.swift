import Foundation

@main struct GateTests {
  static func historyTests() {
    let suite = "desktop-services-gate-tests-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let history = NotificationSeenHistory(defaults: defaults, namespace: "notifications")
    defaults.set(["a|b", "所有者|記号🙂", "a|b|c", "no separator"], forKey: "notifications.seen")
    precondition(history.load() == [["a", "b"], ["所有者", "記号🙂"]], "Migration preserves precisely the unambiguous legacy pairs")
    precondition(defaults.object(forKey: "notifications.seen") == nil)

    let pairs = [["a|b", "c"], ["a", "b|c"], ["所有者|🙂", "記号|é|👩🏽‍💻"], ["[a,b]", "[c,d]"]]
    history.save(pairs)
    let restored = NotificationSeenHistory(defaults: UserDefaults(suiteName: suite)!, namespace: "notifications")
    precondition(restored.load() == pairs, "Versioned property-list pairs round-trip delimiters and Unicode unchanged")
    defaults.set(["legacy|resurrected"], forKey: "notifications.seen")
    precondition(restored.load() == pairs, "Versioned history takes precedence over remaining legacy data")
    history.save([])
    precondition(restored.load().isEmpty, "An empty versioned history must not import old records again")

    let oversized = (0..<514).map { ["scope|🙂", "marker|\($0)"] }
    history.save(oversized)
    precondition(restored.load() == Array(oversized.suffix(512)), "Persisted seen history retains only its newest 512 pairs")
    let gate = NotificationGate(seen: restored.load())
    gate.bind("scope|🙂"); gate.configure(enabled: true, sound: true, badge: true)
    precondition(gate.begin(scope: "scope|🙂", target: "room", marker: "marker|513", configuration: gate.configuration, focused: false) == nil, "Restored structured markers remain deduplicated")
    precondition(gate.begin(scope: "scope|🙂", target: "room", marker: "marker|514", configuration: gate.configuration, focused: false) != nil)
    precondition(gate.seen.count == 512 && gate.seen.last == ["scope|🙂", "marker|514"])
    precondition(NotificationGate(seen: oversized).seen == Array(oversized.suffix(512)), "Gate admission also bounds restored history")

    gate.bindScopes(["scope|🙂", "other"])
    gate.markViewed((0..<1001).map { "viewed|\($0)" }, scope: "scope|🙂")
    precondition(gate.permitted(scope: "scope|🙂", target: "room", marker: "viewed|0", focused: false), "Viewed history evicts its oldest pair after 1,000 markers")
    precondition(!gate.permitted(scope: "scope|🙂", target: "room", marker: "viewed|1", focused: false))
    precondition(!gate.permitted(scope: "scope|🙂", target: "room", marker: "viewed|1000", focused: false))
    precondition(gate.permitted(scope: "other", target: "room", marker: "viewed|1000", focused: false), "Viewed history stays isolated by scope")

    defaults.removeObject(forKey: "notifications.seen.v2")
    defaults.set((0..<514).map { "owner|\($0)" }, forKey: "notifications.seen")
    precondition(history.load() == (2..<514).map { ["owner", "\($0)"] }, "Legacy migration retains the newest 512 unambiguous pairs")
  }

  static func main() {
    historyTests()
    let distinctMarkers = NotificationGate()
    distinctMarkers.bindScopes(["a|b", "a"])
    distinctMarkers.configure(enabled: true, sound: true, badge: true)
    precondition(distinctMarkers.begin(scope: "a|b", target: "room", marker: "c", identifier: "first", configuration: distinctMarkers.configuration, focused: false) != nil)
    precondition(distinctMarkers.begin(scope: "a", target: "room", marker: "b|c", identifier: "second", configuration: distinctMarkers.configuration, focused: false) != nil, "Opaque scope/marker pairs cannot collide on a delimiter")

    let distinctViewed = NotificationGate()
    distinctViewed.bindScopes(["a|b", "a"])
    distinctViewed.configure(enabled: true, sound: true, badge: true)
    distinctViewed.markViewed(["c"], scope: "a|b")
    precondition(distinctViewed.begin(scope: "a", target: "room", marker: "b|c", configuration: distinctViewed.configuration, focused: false) != nil, "Viewed markers cannot suppress a different opaque pair")

    let accounts = NotificationGate()
    precondition(accounts.enqueue(DesktopAction(scope: "a", target: "same-room", marker: "cold-a")))
    precondition(accounts.enqueue(DesktopAction(scope: "b", target: "same-room", marker: "cold-b")))
    accounts.bindScopes(["a", "b"])
    accounts.configure(enabled: true, sound: true, badge: true)
    let aConfiguration = accounts.configureScope("a", enabled: true, sound: false)
    let bConfiguration = accounts.configureScope("b", enabled: true, sound: true)
    precondition(accounts.takeActions().count == 2, "Every registered cold account survives restoration")
    accounts.updateView(targets: ["same-room"], focused: true, scope: "a")
    precondition(accounts.begin(scope: "a", target: "same-room", marker: "shared-event", identifier: "a-card", configuration: aConfiguration, focused: true) == nil)
    let bTicket = accounts.begin(scope: "b", target: "same-room", marker: "shared-event", identifier: "b-card", configuration: bConfiguration, focused: true)!
    precondition(accounts.current(epoch: bTicket, scope: "b", target: "same-room", marker: "shared-event", identifier: "b-card", focused: true), "Viewing the same room in another scope cannot suppress this owner")
    accounts.markViewed(["shared-event"], scope: "a")
    accounts.clearScope("a")
    _ = accounts.configureScope("a", enabled: false, sound: false)
    accounts.bindScopes(["b"])
    precondition(accounts.current(epoch: bTicket, scope: "b", target: "same-room", marker: "shared-event", identifier: "b-card", focused: true), "Read, privacy and logout changes cannot invalidate another scope")
    precondition(!accounts.enqueue(DesktopAction(scope: "a", target: "same-room", marker: "after-logout")))
    precondition(accounts.enqueue(DesktopAction(scope: "b", target: "same-room", marker: "still-active")))
    precondition(accounts.allowsSound("b"))

    for read in [true, false] {
      let cleanup = NotificationGate()
      cleanup.bindScopes(["a", "b"])
      cleanup.configure(enabled: true, sound: true, badge: true)
      let configuration = cleanup.configureScope("a", enabled: true, sound: true)
      _ = cleanup.begin(scope: "a", target: "room", marker: "read", identifier: "card", requestIdentifier: "old-card", configuration: configuration, focused: false)!
      if read { cleanup.markViewed(["read"], scope: "a") }
      else { cleanup.forget(target: "room", scope: "a") }
      let remove = cleanup.removalFilter(scope: "a", target: "room", markers: read ? ["read"] : nil)
      let old = DesktopAction(scope: "a", target: "room", marker: "read")
      // Hold the actual plugin cleanup predicate while quit suspends delivery.
      cleanup.configure(enabled: false, sound: false, badge: false)
      precondition(remove(old, "card", "old-card"), "Suspending delivery cannot abandon an acknowledged read/target clear")
      cleanup.configure(enabled: true, sound: true, badge: true)
      _ = cleanup.begin(scope: "a", target: "room", marker: "new", identifier: "card", requestIdentifier: "new-card", configuration: configuration, focused: false)!
      let snapshot = [
        (old, "card", "old-card"),
        (DesktopAction(scope: "a", target: "room", marker: "new"), "card", "new-card"),
        (DesktopAction(scope: "b", target: "room", marker: "read"), "other-account", "other-account-card"),
        (DesktopAction(scope: "a", target: "other-room", marker: "read"), "other-room", "other-room-card"),
      ]
      let removals = snapshot.filter { remove($0.0, $0.1, $0.2) }.map { $0.2 }
      precondition(removals == ["old-card"], "Delayed cleanup after cancelled quit removes its old physical card and preserves replacements and unrelated owners/targets")
      var delivered = Set(snapshot.map { $0.2 }), pending = delivered
      delivered.subtract(removals); pending.subtract(removals)
      precondition(delivered == ["new-card", "other-account-card", "other-room-card"] && pending == delivered)
    }

    for removalBeforeAdd in [true, false] {
      let replacements = NotificationGate()
      replacements.bindScopes(["a"])
      replacements.configure(enabled: true, sound: true, badge: true)
      let initial = replacements.configureScope("a", enabled: true, sound: true)
      let old = replacements.begin(scope: "a", target: "room", marker: "old", identifier: "logical-card", requestIdentifier: "old-physical", configuration: initial, focused: false)!
      let snapshot = ["old-physical"]
      var delivered: Set<String> = Set(snapshot)
      var pending: Set<String> = Set(snapshot)
      let privacy = replacements.configureScope("a", enabled: true, sound: true)
      replacements.clearScope("a")
      let new = replacements.begin(scope: "a", target: "room", marker: "new", identifier: "logical-card", requestIdentifier: "new-physical", configuration: privacy, focused: false)!
      // The OS may enumerate the old private card before a generic replacement
      // is submitted, then process its removal before or after the new add.
      let removals = snapshot.filter { !replacements.retains(identifier: "logical-card", requestIdentifier: $0) }
      precondition(removals == snapshot, "A pending/failed replacement must never preserve an old private preview")
      if removalBeforeAdd { delivered.subtract(removals); pending.subtract(removals) }
      delivered.insert("new-physical"); pending.insert("new-physical")
      if !removalBeforeAdd { delivered.subtract(removals); pending.subtract(removals) }
      precondition(delivered == ["new-physical"] && pending == ["new-physical"], "A stale clear removes only its captured physical cards, regardless of OS ordering")
      precondition(replacements.current(epoch: new, scope: "a", target: "room", marker: "new", identifier: "logical-card", requestIdentifier: "new-physical", focused: false))
      // An older add completion also owns only its physical request. A newer
      // enumeration may contain both cards and must retain the current one.
      precondition(!replacements.current(epoch: old, scope: "a", target: "room", marker: "old", identifier: "logical-card", requestIdentifier: "old-physical", focused: false))
      delivered.insert("old-physical"); pending.insert("old-physical")
      delivered.remove("old-physical"); pending.remove("old-physical")
      let coalesced = ["logical-card", "old-physical", "new-physical"].filter {
        !replacements.retains(identifier: "logical-card", requestIdentifier: $0)
      }
      precondition(coalesced == ["logical-card", "old-physical"], "Coalescing removes legacy cards and old posts while preserving the latest physical request")
      precondition(delivered == ["new-physical"] && pending == ["new-physical"])
      replacements.markViewed(["new"], scope: "a")
      precondition(!replacements.retains(identifier: "logical-card", requestIdentifier: "new-physical"), "Read and scope clears still remove the latest card")
    }
    let reusedMarker = NotificationGate()
    reusedMarker.bind("a"); reusedMarker.configure(enabled: true, sound: true, badge: true)
    let original = reusedMarker.begin(scope: "a", target: "room", marker: "same", identifier: "logical-card", requestIdentifier: "original-physical", configuration: reusedMarker.configuration, focused: false)!
    for index in 0..<512 {
      _ = reusedMarker.begin(scope: "a", target: "room", marker: "other-\(index)", identifier: "logical-card", requestIdentifier: "physical-\(index)", configuration: reusedMarker.configuration, focused: false)
    }
    _ = reusedMarker.begin(scope: "a", target: "room", marker: "same", identifier: "logical-card", requestIdentifier: "reused-physical", configuration: reusedMarker.configuration, focused: false)!
    precondition(!reusedMarker.current(epoch: original, scope: "a", target: "room", marker: "same", identifier: "logical-card", requestIdentifier: "original-physical", focused: false), "Marker-cache eviction cannot make an old physical request current again")

    let action = DesktopAction(scope: "a", target: "room", marker: "one")
    let gate = NotificationGate()
    precondition(gate.enqueue(action))
    precondition(!gate.enqueue(action))
    gate.bind("a")
    precondition(gate.takeActions().count == 1, "Cold actions survive matching scope restore")
    gate.bind(nil)
    precondition(!gate.enqueue(DesktopAction(scope: "a", target: "room", marker: "stale")), "Logout must not look like unbound startup")
    gate.bind("b")
    precondition(!gate.enqueue(action), "A stale account cannot activate a new scope")
    gate.bind("a"); gate.configure(enabled: true, sound: true, badge: true)
    let previousConfiguration = gate.configuration
    let token = gate.begin(scope: "a", target: "room", marker: "one", configuration: previousConfiguration, focused: false)!
    gate.configure(enabled: true, sound: true, badge: true)
    precondition(!gate.current(epoch: token, scope: "a", target: "room", marker: "one", focused: false), "Configuration changes invalidate in-flight requests")
    precondition(gate.begin(scope: "a", target: "room", marker: "delayed", configuration: previousConfiguration, focused: false) == nil, "A stale request encoded after reconfiguration must also be rejected")
    let next = gate.begin(scope: "a", target: "room", marker: "two", configuration: gate.configuration, focused: false)!
    gate.markViewed(["one"])
    precondition(!gate.canRemove(identifier: "room", markers: ["one"]), "An older read cannot remove a newer unseen alert")
    precondition(gate.current(epoch: next, scope: "a", target: "room", marker: "two", focused: false))
    gate.updateView(targets: ["room"], focused: false)
    precondition(!gate.current(epoch: next, scope: "a", target: "room", marker: "two", focused: true))
    precondition(!gate.current(epoch: next, scope: "a", target: "room", marker: "two", focused: false), "A callback that observes focused visibility must not revive the post after focus changes")
    gate.bind(nil)
    precondition(!gate.current(epoch: next, scope: "a", target: "room", marker: "two", focused: false))
    let views = NotificationGate()
    views.bind("a"); views.configure(enabled: true, sound: true, badge: true)
    views.updateView(targets: ["main-view"], focused: false)
    precondition(views.begin(scope: "a", target: "group", marker: "main", visibilityTarget: "main-view", configuration: views.configuration, focused: true) == nil, "Visible main content remains suppressed")
    let hidden = views.begin(scope: "a", target: "group", marker: "reply", visibilityTarget: "side-view", configuration: views.configuration, focused: true)!
    precondition(views.current(epoch: hidden, scope: "a", target: "group", marker: "reply", focused: true), "A shared routing target does not make hidden content visible")
    views.updateView(targets: ["side-view"], focused: false)
    precondition(!views.current(epoch: hidden, scope: "a", target: "group", marker: "reply", focused: true), "Async OS acceptance and presentation recheck the original visibility context")
    views.updateView(targets: ["main-view"], focused: false)
    precondition(!views.current(epoch: hidden, scope: "a", target: "group", marker: "reply", focused: true), "Hiding a previously viewed context cannot revive its pending notification")
    let unseen = views.begin(scope: "a", target: "group", marker: "unseen-reply", visibilityTarget: "side-view", configuration: views.configuration, focused: true)!
    views.markViewed(["main"])
    precondition(!views.canRemove(identifier: "group", markers: ["main"]), "Reading one context cannot remove an unseen marker from another")
    precondition(views.current(epoch: unseen, scope: "a", target: "group", marker: "unseen-reply", focused: true))
    views.markViewed(["unseen-reply"])
    precondition(!views.current(epoch: unseen, scope: "a", target: "group", marker: "unseen-reply", focused: true), "Actual marker exposure still suppresses the hidden-context notification")
    let replacement = views.begin(scope: "a", target: "group", marker: "new-reply", visibilityTarget: "other-view", configuration: views.configuration, focused: true)!
    precondition(!views.canRemove(identifier: "group", markers: ["reply"]), "An older thread read cannot clear a newer thread card")
    views.configure(enabled: false, sound: false, badge: false)
    precondition(!views.current(epoch: replacement, scope: "a", target: "group", marker: "new-reply", focused: true), "Distinct visibility targets retain configuration invalidation")
    views.configure(enabled: true, sound: true, badge: true)
    let beforeLogout = views.begin(scope: "a", target: "group", marker: "late-reply", visibilityTarget: "side-view", configuration: views.configuration, focused: true)!
    views.bind(nil)
    precondition(!views.current(epoch: beforeLogout, scope: "a", target: "group", marker: "late-reply", focused: true), "Distinct visibility targets retain logout invalidation")
    for replyFirst in [true, false] {
      let pending = NotificationGate()
      pending.bind("a"); pending.configure(enabled: true, sound: true, badge: true)
      pending.updateView(targets: ["main"], focused: false)
      let thread = pending.begin(scope: "a", target: "room", marker: "reply", identifier: "thread-card", visibilityTarget: "thread", configuration: pending.configuration, focused: false)!
      let main = pending.begin(scope: "a", target: "room", marker: "main", identifier: "main-card", visibilityTarget: "main", configuration: pending.configuration, focused: false)!
      // The app gains main-conversation focus after both posts leave Dart,
      // before native settings/add/presentation callbacks run in either order.
      for isReply in replyFirst ? [true, false] : [false, true] {
        let accepted = pending.current(epoch: isReply ? thread : main, scope: "a", target: "room", marker: isReply ? "reply" : "main", identifier: isReply ? "thread-card" : "main-card", focused: true)
        precondition(accepted == isReply, "Focus must only suppress the matching conversation regardless of callback order")
      }
      pending.markViewed(["main"])
      precondition(pending.canRemove(identifier: "main-card", markers: ["main"]), "An unseen sibling card must not block clearing a read card")
      precondition(!pending.canRemove(identifier: "thread-card", markers: ["main"]))
      precondition(pending.current(epoch: thread, scope: "a", target: "room", marker: "reply", identifier: "thread-card", focused: true))
      let newer = pending.begin(scope: "a", target: "room", marker: "new-reply", identifier: "thread-card", visibilityTarget: "thread", configuration: pending.configuration, focused: true)!
      pending.markViewed(["reply"])
      precondition(!pending.canRemove(identifier: "thread-card", markers: ["reply"]), "An old read cannot remove a newer replacement in the same conversation")
      precondition(pending.canRemove(identifier: "main-card", markers: ["main"]))
      precondition(pending.current(epoch: newer, scope: "a", target: "room", marker: "new-reply", identifier: "thread-card", focused: true))
      pending.forget(target: "room")
      precondition(!pending.current(epoch: newer, scope: "a", target: "room", marker: "new-reply", identifier: "thread-card", focused: false), "Leaving a routing group invalidates every conversation")
    }
    let multiple = NotificationGate()
    multiple.bind("a"); multiple.configure(enabled: true, sound: true, badge: true)
    let mainEpoch = multiple.begin(scope: "a", target: "group", marker: "main", identifier: "main-card", visibilityTarget: "main", configuration: multiple.configuration, focused: false)!
    let sideEpoch = multiple.begin(scope: "a", target: "group", marker: "side", identifier: "side-card", visibilityTarget: "side", configuration: multiple.configuration, focused: false)!
    let hiddenEpoch = multiple.begin(scope: "a", target: "group", marker: "hidden", identifier: "hidden-card", visibilityTarget: "hidden", configuration: multiple.configuration, focused: false)!
    multiple.updateView(targets: ["main", "side"], focused: false)
    precondition(multiple.current(epoch: mainEpoch, scope: "a", target: "group", marker: "main", identifier: "main-card", focused: false), "Registering a visible context while unfocused does not suppress delivery")
    precondition(multiple.current(epoch: sideEpoch, scope: "a", target: "group", marker: "side", identifier: "side-card", focused: false))
    multiple.updateView(targets: ["main", "side"], focused: true)
    for target in ["main", "side"] {
      let epoch = target == "main" ? mainEpoch : sideEpoch
      precondition(!multiple.current(epoch: epoch, scope: "a", target: "group", marker: target, identifier: "\(target)-card", focused: true), "Both visible contexts suppress delayed delivery/presentation without waiting for read markers")
      precondition(!multiple.current(epoch: epoch, scope: "a", target: "group", marker: target, identifier: "\(target)-card", focused: false), "Losing focus cannot replay previously suppressed posts")
      precondition(multiple.begin(scope: "a", target: "group", marker: "suppressed-\(target)", identifier: "\(target)-card", visibilityTarget: target, configuration: multiple.configuration, focused: true) == nil, "Both visible contexts suppress newly submitted notifications")
    }
    precondition(multiple.current(epoch: hiddenEpoch, scope: "a", target: "group", marker: "hidden", identifier: "hidden-card", focused: true), "An unseen sibling in the same routing group still notifies")
    multiple.updateView(targets: ["side"], focused: true)
    precondition(!multiple.current(epoch: mainEpoch, scope: "a", target: "group", marker: "main", identifier: "main-card", focused: true), "Replacing the target set cannot replay a previously suppressed post")
    precondition(multiple.begin(scope: "a", target: "group", marker: "new-main", identifier: "main-card", visibilityTarget: "main", configuration: multiple.configuration, focused: true) != nil, "Removing a target permits new notifications for that now-hidden content")
    precondition(!multiple.current(epoch: sideEpoch, scope: "a", target: "group", marker: "side", identifier: "side-card", focused: true), "Removing one target keeps the other suppressed")
    multiple.updateView(targets: [], focused: false)
    precondition(!multiple.current(epoch: sideEpoch, scope: "a", target: "group", marker: "side", identifier: "side-card", focused: true), "An empty set does not revive old suppressed posts")
    precondition(multiple.begin(scope: "a", target: "group", marker: "new-side", identifier: "side-card", visibilityTarget: "side", configuration: multiple.configuration, focused: true) != nil, "An empty set permits new notifications for all targets")
    precondition(multiple.begin(scope: "a", target: "group", marker: "suppressed-side", identifier: "side-card", visibilityTarget: "side", configuration: multiple.configuration, focused: true) == nil, "Suppressed notifications must not replay after their target is hidden")
    multiple.updateView(targets: ["main", "side"], focused: false)
    multiple.bind("b")
    precondition(!multiple.current(epoch: hiddenEpoch, scope: "a", target: "group", marker: "hidden", identifier: "hidden-card", focused: true), "Scope changes invalidate old pending posts")
    precondition(multiple.begin(scope: "b", target: "group", marker: "new-scope", visibilityTarget: "side", configuration: multiple.configuration, focused: true) != nil, "Scope changes clear every old visibility target")
    for focusBeforeView in [true, false] {
      let transient = NotificationGate()
      transient.bind("a"); transient.configure(enabled: true, sound: true, badge: true)
      let visible = transient.begin(scope: "a", target: "group", marker: "visible", identifier: "visible-card", visibilityTarget: "side", configuration: transient.configuration, focused: false)!
      let sibling = transient.begin(scope: "a", target: "group", marker: "sibling", identifier: "sibling-card", visibilityTarget: "hidden", configuration: transient.configuration, focused: false)!
      // Cover both channel ordering (view arrives while already focused) and
      // native focus acquisition while the target set is already registered.
      transient.updateView(targets: ["main", "side"], focused: focusBeforeView)
      if !focusBeforeView { transient.updateFocus(true) }
      transient.updateFocus(false)
      transient.updateView(targets: [], focused: false)
      precondition(!transient.current(epoch: visible, scope: "a", target: "group", marker: "visible", identifier: "visible-card", focused: false), "Transient focused visibility before an async callback permanently suppresses the matching post")
      precondition(transient.current(epoch: sibling, scope: "a", target: "group", marker: "sibling", identifier: "sibling-card", focused: false), "Transient focused visibility preserves unrelated pending posts")
    }
    var revivedPosts: [String] = []
    for cumulative in [false, true] {
      let clears = NotificationGate()
      clears.bind("a"); clears.configure(enabled: true, sound: true, badge: true)
      let cleared = clears.begin(scope: "a", target: "group", marker: "cleared", identifier: "cleared-card", configuration: clears.configuration, focused: false)!
      let sibling = clears.begin(scope: "a", target: "group", marker: "sibling", identifier: "sibling-card", configuration: clears.configuration, focused: false)!
      _ = clears.begin(scope: "a", target: "group", marker: "replaced", identifier: "replacement-card", configuration: clears.configuration, focused: false)!
      let replacement = clears.begin(scope: "a", target: "group", marker: "replacement", identifier: "replacement-card", configuration: clears.configuration, focused: false)!
      clears.markViewed(["replaced"])
      let otherMarkers = (0..<1000).map { "other-\($0)" }
      if cumulative {
        clears.markViewed(["cleared"])
        precondition(!clears.current(epoch: cleared, scope: "a", target: "group", marker: "cleared", identifier: "cleared-card", focused: false), "The original clear must invalidate the pending post before cache eviction")
        for marker in otherMarkers { clears.markViewed([marker]) }
      } else {
        clears.markViewed(["cleared"] + otherMarkers)
      }
      // Settings, add-completion and presentation callbacks can all arrive
      // after other clears have evicted this marker from bounded history.
      if clears.current(epoch: cleared, scope: "a", target: "group", marker: "cleared", identifier: "cleared-card", focused: false) {
        revivedPosts.append(cumulative ? "cumulative clears" : "1001-marker batch")
      }
      precondition(clears.canRemove(identifier: "cleared-card", markers: ["cleared"]), "The cleared card remains removable by the OS cleanup callback")
      precondition(clears.current(epoch: sibling, scope: "a", target: "group", marker: "sibling", identifier: "sibling-card", focused: false), "Clearing markers must preserve unrelated cards in the same target")
      precondition(clears.current(epoch: replacement, scope: "a", target: "group", marker: "replacement", identifier: "replacement-card", focused: false), "A clear for an older marker must preserve its newer replacement")
      precondition(!clears.canRemove(identifier: "replacement-card", markers: ["replaced"]), "Delayed cleanup must not remove the newer replacement")
      let afterClear = clears.begin(scope: "a", target: "group", marker: "after-clear", identifier: "cleared-card", configuration: clears.configuration, focused: false)!
      precondition(clears.current(epoch: afterClear, scope: "a", target: "group", marker: "after-clear", identifier: "cleared-card", focused: false), "New content can reuse a cleared card identifier")
      precondition(!clears.canRemove(identifier: "cleared-card", markers: ["cleared"]), "Late cleanup of the cleared post cannot remove new content")
      clears.updateView(targets: ["group"], focused: true)
      clears.markViewed(otherMarkers)
      clears.updateView(targets: [], focused: false)
      precondition(!clears.current(epoch: afterClear, scope: "a", target: "group", marker: "after-clear", identifier: "cleared-card", focused: false), "Viewed-cache eviction cannot replay focused-visible suppression")
    }
    precondition(revivedPosts.isEmpty, "Cleared pending posts revived after: \(revivedPosts.joined(separator: ", "))")
    let bounded = NotificationGate()
    for i in 0..<100 { precondition(bounded.enqueue(DesktopAction(scope: "a", target: "t", marker: "\(i)"))) }
    precondition(bounded.takeActions().count == 32)
    let mismatch = NotificationGate(); mismatch.enqueue(action); mismatch.bind("b")
    precondition(mismatch.takeActions().isEmpty)
    let badges = NotificationGate()
    badges.bind("a"); badges.configure(enabled: true, sound: true, badge: true)
    let unread = badges.beginBadgeUpdate()
    let cleared = badges.beginBadgeUpdate()
    precondition(!badges.currentBadgeUpdate(unread), "Clearing a badge invalidates a delayed positive settings callback")
    precondition(badges.currentBadgeUpdate(cleared))
    let newer = badges.beginBadgeUpdate()
    precondition(!badges.currentBadgeUpdate(cleared), "Only the latest unread count can publish a badge")
    precondition(badges.currentBadgeUpdate(newer))
    badges.clear()
    precondition(!badges.currentBadgeUpdate(newer), "Clearing notifications invalidates pending badge callbacks")
    let beforeScope = badges.beginBadgeUpdate()
    badges.bind("b")
    precondition(!badges.currentBadgeUpdate(beforeScope))
    let beforeConfiguration = badges.beginBadgeUpdate()
    badges.configure(enabled: false, sound: true, badge: true)
    precondition(!badges.currentBadgeUpdate(beforeConfiguration))
    print("Native notification gate: cold restore, logout, stale scope, privacy race, multiple visible targets, focus/read race, viewed-marker eviction and bounds passed.")
  }
}
