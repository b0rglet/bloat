import Foundation

@main struct GateTests {
  static func main() {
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
