import Cocoa
import Darwin
import FlutterMacOS

// Withdraw the app before Flutter starts awaiting durable writes. Flutter owns
// the decision to approve exit; end the process only after that approval.
final class AppQuitPresentation {
  private var channel: FlutterMethodChannel?
  private var windows: [NSWindow] = []
  private var policy: NSApplication.ActivationPolicy = .regular
  private(set) var isWithdrawn = false
  private var attemptPending = false
  private(set) var userInitiated = false

  func attach(_ messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: "dev.slopbot.bloat/quit", binaryMessenger: messenger)
    self.channel = channel
    channel.setMethodCallHandler { [weak self] call, reply in
      switch call.method {
      case "begin": self?.begin(); reply(nil)
      case "restore": self?.restore(); reply(nil)
      case "finish": self?.attemptPending = false; self?.userInitiated = false; self?.restore(); reply(nil)
      case "userInitiated": reply(self?.userInitiated ?? false)
      default: reply(FlutterMethodNotImplemented)
      }
    }
  }

  func requestUserQuit(_ sender: Any?) {
    // Flutter marks its termination handler ready before the asynchronous Dart
    // reply arrives. A second menu action must not bypass that pending reply.
    guard !attemptPending else { return }
    userInitiated = true
    NSApp.terminate(sender)
  }

  func finishTerminationIfApproved(_ reply: NSApplication.TerminateReply) -> NSApplication.TerminateReply {
    // Flutter returns terminateNow only once it approves process exit (or has
    // no running engine). Checked local saves run before that approval. Native
    // work may still post replies, so do not let AppKit's termination observers
    // tear down the Dart VM underneath it. End the entire process together.
    // Cancelled quit and same-process reopening never take this branch.
    if reply == .terminateNow { Darwin._exit(EXIT_SUCCESS) }
    return reply
  }

  func beginFromAppKit() {
    // Repeated Cmd+Q must not hide an outstanding save-failure dialog.
    guard !attemptPending else { return }
    attemptPending = true
    begin()
  }

  func begin() {
    guard !isWithdrawn else { return }
    attemptPending = true
    isWithdrawn = true
    policy = NSApp.activationPolicy()
    windows = NSApp.windows.filter { $0.isVisible || $0.isMiniaturized }
    for window in windows { window.orderOut(nil) }
    NSApp.hide(nil)
    NSApp.setActivationPolicy(.prohibited)
  }

  func restore() {
    guard isWithdrawn else { return }
    isWithdrawn = false
    NSApp.setActivationPolicy(policy)
    for window in windows {
      if window.isMiniaturized { window.deminiaturize(nil) }
      window.makeKeyAndOrderFront(nil)
    }
    // Quit can start with the main window already closed.
    if windows.isEmpty {
      NSApp.windows.first(where: { $0.contentViewController is FlutterViewController })?
        .makeKeyAndOrderFront(nil)
    }
    windows.removeAll()
    NSApp.unhide(nil)
    NSApp.activate(ignoringOtherApps: true)
  }

  @discardableResult func reopen() -> Bool {
    guard attemptPending else { return false }
    channel?.invokeMethod("reopen", arguments: nil)
    if isWithdrawn {
      restore()
    } else {
      // A save-failure dialog may already have restored the app, which the user
      // subsequently moved behind another application.
      NSApp.windows.first(where: { $0.contentViewController is FlutterViewController })?
        .makeKeyAndOrderFront(nil)
      NSApp.activate(ignoringOtherApps: true)
    }
    return true
  }
}
