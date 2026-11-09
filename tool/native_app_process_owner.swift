import Foundation
import Darwin

@main private struct AppProcessOwnerFixture {
  static func main() {
    guard CommandLine.arguments.count == 4 else { exit(2) }
    let mode = CommandLine.arguments[1]
    let root = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
    let identifier = CommandLine.arguments[3]
    if mode.hasPrefix("guard-") {
      AppProcessOwner.requirePrimary(supportRoot: root, identifier: identifier)
      AppProcessOwner.requirePrimary(supportRoot: root, identifier: identifier)
      print("primary \(getpid())")
      fflush(stdout)
      if mode == "guard-hold" { _ = readLine() }
      return
    }
    do {
      switch try AppProcessLease.acquire(supportRoot: root, identifier: identifier) {
      case .primary(let lease):
        precondition(fcntl(lease.descriptor, F_GETFD) & FD_CLOEXEC != 0)
        print("primary \(getpid())")
        fflush(stdout)
        withExtendedLifetime(lease) {
          if mode == "hold" { _ = readLine() }
        }
      case .secondary(let process):
        print("secondary \(process ?? 0)")
      }
    } catch {
      print("unavailable")
      exit(1)
    }
  }
}
