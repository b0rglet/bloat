import Cocoa
import Darwin
import FlutterMacOS

// Give explicit user quit a short opportunity to save, then end the process.
// System termination remains checked; only an explicit reopen cancels a user quit.
final class AppQuitPresentation {
  static let userQuitDeadlineMilliseconds = 200
  private var channel: FlutterMethodChannel?
  private weak var mainWindow: NSWindow?
  private var windows: [(window: NSWindow, minimized: Bool)] = []
  private var policy: NSApplication.ActivationPolicy = .regular
  private(set) var isWithdrawn = false
  private var attemptPending = false
  private(set) var userInitiated = false
  private let userQuitDeadline = UserQuitDeadline()

  init(window: NSWindow? = nil) { mainWindow = window }

  func bindMainWindow(_ window: NSWindow?) { mainWindow = window }

  func attach(_ messenger: FlutterBinaryMessenger, window: NSWindow? = nil) {
    if let window = window { mainWindow = window }
    let channel = FlutterMethodChannel(name: "dev.slopbot.bloat/quit", binaryMessenger: messenger)
    self.channel = channel
    channel.setMethodCallHandler { [weak self] call, reply in
      switch call.method {
      case "begin": self?.begin(); reply(nil)
      case "restore": self?.restore(); reply(nil)
      case "finish": self?.finish(); reply(nil)
      case "userInitiated": reply(self?.userInitiated ?? false)
      default: reply(FlutterMethodNotImplemented)
      }
    }
  }

  func requestUserQuit(_ sender: Any?) {
    let deadline = DispatchTime.now() + .milliseconds(Self.userQuitDeadlineMilliseconds)
    // Arm before AppKit/Flutter can block, including a user quit that arrives
    // while an earlier system termination or account recovery is still pending.
    // Repeated requests keep the original deadline.
    userQuitDeadline.arm(at: deadline)
    userInitiated = true
    // Flutter marks its termination handler ready before the asynchronous Dart
    // reply arrives. A second menu action must not bypass that pending reply.
    guard !attemptPending else {
      // An earlier checked quit may have restored a save-failure dialog.
      // Withdraw it for this explicit quit without re-entering termination.
      begin()
      return
    }
    NSApp.terminate(sender)
  }

  func finishTerminationIfApproved(_ reply: NSApplication.TerminateReply) -> NSApplication.TerminateReply {
    // Flutter returns terminateNow only once it approves process exit (or has
    // no running engine). Checked local saves run before that approval. Native
    // work may still post replies, so do not let AppKit's termination observers
    // tear down the Dart VM underneath it. End the entire process together.
    // The independent user deadline also ends the process if approval stalls.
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
      .map { (window: $0, minimized: $0.isMiniaturized) }
    for entry in windows { entry.window.orderOut(nil) }
    NSApp.hide(nil)
    NSApp.setActivationPolicy(.prohibited)
  }

  func restore() {
    // Save failures and automatic Flutter cancellation cannot turn an explicit
    // user quit back into an indefinitely running application.
    guard !userQuitDeadline.isArmed else { return }
    guard isWithdrawn else { return }
    isWithdrawn = false
    NSApp.setActivationPolicy(policy)
    // Restore visible auxiliary windows without unminimizing them or letting
    // an arbitrary window take focus from the save-failure dialog.
    for entry in windows where !entry.minimized { entry.window.orderFront(nil) }
    // The primary window may have been closed before quit, even when another
    // window was visible. Its native content controller may wrap Flutter.
    showMainWindow()
    windows.removeAll()
    NSApp.unhide(nil)
    NSApp.activate(ignoringOtherApps: true)
  }

  func finish() {
    guard !userQuitDeadline.isArmed else { return }
    attemptPending = false
    userInitiated = false
    restore()
  }

  @discardableResult func reopen() -> Bool {
    guard attemptPending || userQuitDeadline.isArmed else { return false }
    // Reopening is the explicit reversal of the user's quit request. Disarm
    // before restoring chrome or calling Flutter, either of which can stall.
    userQuitDeadline.cancel()
    userInitiated = false
    channel?.invokeMethod("reopen", arguments: nil)
    if isWithdrawn {
      restore()
    } else {
      // A save-failure dialog may already have restored the app, which the user
      // subsequently moved behind another application.
      showMainWindow()
      NSApp.activate(ignoringOtherApps: true)
    }
    return true
  }

  func showMainWindow() {
    guard let window = mainWindow else { return }
    if window.isMiniaturized { window.deminiaturize(nil) }
    window.makeKeyAndOrderFront(nil)
  }
}

// This deadline belongs to Bloat's quit policy, not the desktop-services plugin.
// It runs on its own queue so a blocked main thread, Dart isolate or native save
// cannot postpone process termination. No helper process is created.
private final class UserQuitDeadline {
  private let queue = DispatchQueue(label: "dev.slopbot.bloat.user-quit-deadline", qos: .userInteractive)
  private let lock = NSLock()
  private var timer: DispatchSourceTimer?
  private var generation: UInt64 = 0

  var isArmed: Bool {
    lock.lock()
    defer { lock.unlock() }
    return timer != nil
  }

  func arm(at deadline: DispatchTime) {
    lock.lock()
    defer { lock.unlock() }
    guard timer == nil else { return }
    generation &+= 1
    let attempt = generation
    let source = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
    timer = source
    source.setEventHandler { [self] in
      lock.lock()
      guard timer != nil && generation == attempt else { lock.unlock(); return }
      // Serialize the final decision with explicit reopen. _exit bypasses
      // AppKit/VM teardown and stops every thread together without waiting for
      // async cleanup; once the deadline wins, there is nothing left to cancel.
      Darwin._exit(EXIT_SUCCESS)
    }
    source.schedule(deadline: deadline, leeway: .nanoseconds(0))
    source.resume()
  }

  func cancel() {
    lock.lock()
    let pending = timer
    timer = nil
    generation &+= 1
    lock.unlock()
    pending?.cancel()
  }
}
