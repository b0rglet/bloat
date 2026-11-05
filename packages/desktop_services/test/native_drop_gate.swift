import Foundation

@main struct DropGateTests {
  static func main() {
    let gate = DesktopDropGate()
    precondition(gate.current == nil, "Drops are unavailable until a caller binds a destination")
    let room = DesktopDropContext(context: "owner", epoch: 1)
    gate.bind(room)
    let captured = gate.current!
    gate.bind(DesktopDropContext(context: "owner", epoch: 2))
    precondition(!gate.accepts(captured), "A delayed read cannot follow a destination switch")
    gate.bind(DesktopDropContext(context: "owner", epoch: 3))
    precondition(!gate.accepts(captured), "Returning to the original room cannot revive an old read")
    precondition(gate.accepts(gate.current!))
    gate.bind(nil)
    precondition(!gate.accepts(captured), "Unbinding during logout rejects old reads")
    gate.bind(DesktopDropContext(context: "other-owner", epoch: 1))
    precondition(!gate.accepts(captured), "A new account owner cannot accept the old account's drop")
    precondition(captured.wire["context"] as? String == "owner")
    precondition((captured.wire["epoch"] as? NSNumber)?.int64Value == 1)
    precondition(DesktopDropContext.decode(captured.wire) == captured)
    precondition(DesktopDropContext.decode(["context":"owner", "epoch":true]) == nil)
    precondition(DesktopDropContext.decode(["context":"owner", "epoch":1.5]) == nil)
    precondition(DesktopDropContext.decode(["context":"owner", "epoch":-1]) == nil)
    precondition(DesktopDropContext.decode(["context":"", "epoch":1]) == nil)
    precondition(DesktopDropContext.decode(["context":"owner", "epoch":NSNumber(value: Int64.max)])?.epoch == Int64.max)
    print("Native drop gate: capture, destination changes, logout and owner changes passed.")
  }
}
