import Cocoa
import Darwin
import FlutterMacOS

// No Flutter engine, account, window or OS credential storage. The delegate
// models a Flutter termination reply that is stalled or arrives promptly.
private func emit(_ kind: String, _ values: [String: Any] = [:]) {
  var record = values
  record["kind"] = kind
  let data = try! JSONSerialization.data(withJSONObject: record)
  FileHandle.standardOutput.write(data + Data([10]))
}

final class DeadlineProbeDelegate: NSObject, NSApplicationDelegate {
  let scenario: String
  let route: String
  let presentation = AppQuitPresentation()
  private var menu: NSMenu!
  private var terminations = 0
  private var requests = 0

  init(scenario: String, route: String) {
    self.scenario = scenario
    self.route = route
  }

  func applicationDidFinishLaunching(_ notification: Notification) {
    let main = NSMenu()
    let application = NSMenuItem()
    menu = NSMenu(title: "Quit Deadline Probe")
    // No running Flutter responder chain exists to validate this fixture item.
    menu.autoenablesItems = false
    let quit = NSMenuItem(title: "Quit Deadline Probe", action: #selector(requestQuit(_:)), keyEquivalent: "q")
    quit.target = self
    quit.keyEquivalentModifierMask = [.command]
    menu.addItem(quit)
    application.submenu = menu
    main.addItem(application)
    NSApp.mainMenu = main
    emit("ready", ["deadline_ms": AppQuitPresentation.userQuitDeadlineMilliseconds])
    DispatchQueue.global(qos: .userInitiated).async {
      guard readLine() == "start" else { Darwin._exit(2) }
      DispatchQueue.main.async { self.start() }
    }
    // Test-owned safety net; success must occur before this fires.
    DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 5) {
      Darwin._exit(2)
    }
  }

  @objc private func requestQuit(_ sender: Any?) {
    requests += 1
    emit("request", ["count": requests])
    presentation.requestUserQuit(sender)
  }

  private func userQuit() {
    if route == "keyboard" {
      let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command],
        timestamp: 0, windowNumber: 0, context: nil, characters: "q",
        charactersIgnoringModifiers: "q", isARepeat: false, keyCode: 12)!
      precondition(NSApp.mainMenu!.performKeyEquivalent(with: event))
    } else {
      menu.performActionForItem(at: 0)
    }
  }

  private func start() {
    if scenario == "repeated" {
      for delay in [0.08, 0.16] {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
          // The initial request uses AppKit dispatch. Repeat its action target
          // directly so NSMenu's highlight delay cannot consume this deadline.
          self.requestQuit(nil)
        }
      }
    } else if scenario == "reopen" {
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
        precondition(self.presentation.reopen())
        emit("reopened")
      }
    } else if scenario == "restore" {
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
        self.presentation.restore()
        emit("restored", ["withdrawn": self.presentation.isWithdrawn])
      }
    } else if scenario == "finish" {
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
        self.presentation.finish()
        emit("finished", ["withdrawn": self.presentation.isWithdrawn,
                          "user_initiated": self.presentation.userInitiated])
      }
    } else if scenario == "approved" {
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) {
        emit("approved")
        _ = self.presentation.finishTerminationIfApproved(.terminateNow)
      }
    }
    if scenario == "system" || scenario == "reopen" {
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
        emit("survived", ["terminations": self.terminations])
        Darwin._exit(EXIT_SUCCESS)
      }
    }
    if scenario == "pending-system" {
      // A system save-failure dialog was already restored when the user quits.
      presentation.beginFromAppKit()
      presentation.restore()
      precondition(!presentation.isWithdrawn)
      userQuit()
      emit("pending-user", ["withdrawn": presentation.isWithdrawn])
    } else if scenario == "system" {
      NSApp.terminate(nil)
    } else {
      userQuit()
    }
  }

  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    terminations += 1
    presentation.beginFromAppKit()
    emit("termination", ["user_initiated": presentation.userInitiated])
    if scenario == "blocked" {
      // A Dart timer or main-queue timer cannot rescue this native stall.
      Thread.sleep(forTimeInterval: 2)
    }
    // terminateLater blocks AppKit's caller in this engine-free host. Keep it
    // for the stalled case; cancel models a pending asynchronous Flutter reply
    // for the scenarios that must exercise subsequent main-thread actions.
    return presentation.finishTerminationIfApproved(scenario == "stalled" ? .terminateLater : .terminateCancel)
  }
}

@main struct QuitDeadlineProbe {
  static func main() {
    let arguments = Array(CommandLine.arguments.dropFirst())
    guard arguments.count == 2 else { Darwin._exit(2) }
    let app = NSApplication.shared
    let delegate = DeadlineProbeDelegate(scenario: arguments[0], route: arguments[1])
    app.delegate = delegate
    app.setActivationPolicy(.prohibited)
    app.run()
    withExtendedLifetime(delegate) {}
  }
}
