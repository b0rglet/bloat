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
    gate.updateView(target: "room", suppress: true)
    precondition(!gate.current(epoch: next, scope: "a", target: "room", marker: "two", focused: true))
    precondition(gate.current(epoch: next, scope: "a", target: "room", marker: "two", focused: false))
    gate.bind(nil)
    precondition(!gate.current(epoch: next, scope: "a", target: "room", marker: "two", focused: false))
    let views = NotificationGate()
    views.bind("a"); views.configure(enabled: true, sound: true, badge: true)
    views.updateView(target: "main-view", suppress: true)
    precondition(views.begin(scope: "a", target: "group", marker: "main", visibilityTarget: "main-view", configuration: views.configuration, focused: true) == nil, "Visible main content remains suppressed")
    let hidden = views.begin(scope: "a", target: "group", marker: "reply", visibilityTarget: "side-view", configuration: views.configuration, focused: true)!
    precondition(views.current(epoch: hidden, scope: "a", target: "group", marker: "reply", focused: true), "A shared routing target does not make hidden content visible")
    views.updateView(target: "side-view", suppress: true)
    precondition(!views.current(epoch: hidden, scope: "a", target: "group", marker: "reply", focused: true), "Async OS acceptance and presentation recheck the original visibility context")
    views.updateView(target: "main-view", suppress: true)
    views.markViewed(["main"])
    precondition(!views.canRemove(identifier: "group", markers: ["main"]), "Reading one context cannot remove an unseen marker from another")
    precondition(views.current(epoch: hidden, scope: "a", target: "group", marker: "reply", focused: true))
    views.markViewed(["reply"])
    precondition(!views.current(epoch: hidden, scope: "a", target: "group", marker: "reply", focused: true), "Actual marker exposure still suppresses the hidden-context notification")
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
      pending.updateView(target: "main", suppress: true)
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
    print("Native notification gate: cold restore, logout, stale scope, privacy race, focus/read race and bounds passed.")
  }
}
