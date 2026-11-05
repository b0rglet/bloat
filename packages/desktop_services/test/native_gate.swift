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
    precondition(!gate.canRemove(target: "room", markers: ["one"]), "An older read cannot remove a newer unseen alert")
    precondition(gate.current(epoch: next, scope: "a", target: "room", marker: "two", focused: false))
    gate.updateView(target: "room", suppress: true)
    precondition(!gate.current(epoch: next, scope: "a", target: "room", marker: "two", focused: true))
    precondition(gate.current(epoch: next, scope: "a", target: "room", marker: "two", focused: false))
    gate.bind(nil)
    precondition(!gate.current(epoch: next, scope: "a", target: "room", marker: "two", focused: false))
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
