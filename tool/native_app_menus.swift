import Cocoa
import FlutterMacOS

// This fixture invokes menu actions without starting a Dart engine. Production
// supplies the factory from MainFlutterWindow.swift with generated plugins.
func makeAppWindowHost(delegate: AppDelegate) -> AppWindowHost? {
  nil
}

private final class MultiWindowMenuDelegate: AppDelegate {
  override var usesMultiWindow: Bool { true }
}

private final class MenuMessenger: NSObject, FlutterBinaryMessenger {
  init(channel: String = "dev.slopbot.bloat/settings") { expectedChannel = channel }
  private let expectedChannel: String
  var requests = 0
  var reply: FlutterBinaryReply?
  func send(onChannel channel: String, message: Data?) {
    send(onChannel: channel, message: message, binaryReply: nil)
  }
  func send(onChannel channel: String, message: Data?, binaryReply: FlutterBinaryReply?) {
    precondition(channel == expectedChannel)
    guard let message = message else { preconditionFailure("Missing menu request") }
    let call = FlutterStandardMethodCodec.sharedInstance().decodeMethodCall(message)
    precondition(call.method == "show")
    requests += 1
    reply = binaryReply
  }
  func setMessageHandlerOnChannel(_ channel: String, binaryMessageHandler: FlutterBinaryMessageHandler?) -> FlutterBinaryMessengerConnection { 1 }
  func cleanUpConnection(_ connection: FlutterBinaryMessengerConnection) {}
  func finish(_ accepted: Bool) {
    let callback = reply
    reply = nil
    callback?(FlutterStandardMethodCodec.sharedInstance().encodeSuccessEnvelope(accepted))
  }
}

private final class MenuWindow: NSWindow {
  var minimized = false
  var reveals = 0
  var unminimizes = 0
  override var isMiniaturized: Bool { minimized }
  override func deminiaturize(_ sender: Any?) {
    minimized = false
    unminimizes += 1
  }
  // Keep this synthetic window invisible and never take keyboard focus.
  override func makeKeyAndOrderFront(_ sender: Any?) { reveals += 1 }
}

@main private struct AppMenuTests {
  static func main() throws {
    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)
    if CommandLine.arguments.dropFirst().contains("--failed-host") {
      // Invoke the real launch path with a failed factory in a separate process;
      // it must diagnose and exit instead of leaving a windowless app alive.
      MultiWindowMenuDelegate().applicationDidFinishLaunching(
        Notification(name: NSApplication.didFinishLaunchingNotification))
      preconditionFailure("A failed native window host must terminate startup")
    }
    let delegate = AppDelegate()
    let messenger = MenuMessenger()
    let window = MenuWindow(contentRect: NSRect(x: -20000, y: -20000, width: 32, height: 32),
      styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    delegate.quitPresentation.attach(messenger, window: window)
    delegate.attachSettingsMenu(messenger)

    // Take the actual menu title, shortcut and target/action from the nib source.
    let document = try XMLDocument(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
    let settings = try document.nodes(forXPath: "//menuItem[@id='BOF-NM-1cW']").first as! XMLElement
    let action = try settings.nodes(forXPath: "connections/action").first as! XMLElement
    let targetID = action.attribute(forName: "target")!.stringValue!
    let target = try document.nodes(forXPath: "//customObject[@id='\(targetID)']").first as! XMLElement
    precondition(target.attribute(forName: "customClass")!.stringValue == "AppDelegate")
    let item = NSMenuItem(title: settings.attribute(forName: "title")!.stringValue!,
      action: NSSelectorFromString(action.attribute(forName: "selector")!.stringValue!),
      keyEquivalent: settings.attribute(forName: "keyEquivalent")!.stringValue!)
    item.target = delegate
    precondition(item.title == "Settings…" && item.keyEquivalent == ",")
    precondition(item.keyEquivalentModifierMask == .command)
    precondition(delegate.responds(to: item.action!))
    let menu = NSMenu()
    menu.addItem(item)

    precondition(app.sendAction(item.action!, to: item.target, from: item))
    precondition(messenger.requests == 1)
    messenger.finish(false)
    precondition(window.reveals == 0, "Declined requests must not reveal a window")

    let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
      timestamp: 0, windowNumber: 0, context: nil, characters: ",",
      charactersIgnoringModifiers: ",", isARepeat: false, keyCode: 43)!
    precondition(menu.performKeyEquivalent(with: event), "Cmd+, must dispatch the native item")
    precondition(messenger.requests == 2)
    window.minimized = true
    messenger.finish(true)
    precondition(window.reveals == 1 && window.unminimizes == 1 && !window.minimized)

    // A successful reply must not reverse a quit that began while Dart answered.
    precondition(app.sendAction(item.action!, to: item.target, from: item))
    delegate.quitPresentation.begin()
    messenger.finish(true)
    precondition(window.reveals == 1)
    precondition(app.sendAction(item.action!, to: item.target, from: item))
    precondition(messenger.requests == 3, "Withdrawn apps must ignore new Settings requests")

    // A separate Settings window owns its focus. A successful menu response
    // must not reveal or unminimize main and steal that focus back.
    let multiDelegate = MultiWindowMenuDelegate()
    let multiMessenger = MenuMessenger()
    multiDelegate.quitPresentation.attach(multiMessenger, window: window)
    multiDelegate.attachSettingsMenu(multiMessenger)
    item.target = multiDelegate
    window.minimized = true
    precondition(menu.performKeyEquivalent(with: event))
    multiMessenger.finish(true)
    precondition(window.reveals == 1 && window.minimized,
      "Multi-window Settings must not reveal main")
    multiDelegate.quitPresentation.begin()
    precondition(app.sendAction(item.action!, to: item.target, from: item))
    precondition(multiMessenger.requests == 1)

    // About follows its real nib action, preserving the implicit-view fallback
    // while leaving main hidden/minimized in the native multi-window host.
    let about = try document.nodes(forXPath: "//menuItem[@id='5kV-Vb-QxS']").first as! XMLElement
    let aboutAction = try about.nodes(forXPath: "connections/action").first as! XMLElement
    precondition(aboutAction.attribute(forName: "target")!.stringValue == targetID)
    precondition(aboutAction.attribute(forName: "selector")!.stringValue == "showBloatAbout:")
    let aboutItem = NSMenuItem(title: about.attribute(forName: "title")!.stringValue!,
      action: NSSelectorFromString(aboutAction.attribute(forName: "selector")!.stringValue!), keyEquivalent: "")
    let aboutDelegate = AppDelegate()
    let aboutMessenger = MenuMessenger(channel: "dev.slopbot.bloat/about")
    aboutDelegate.quitPresentation.attach(aboutMessenger, window: window)
    aboutDelegate.attachAboutMenu(aboutMessenger)
    aboutItem.target = aboutDelegate
    let beforeAbout = window.reveals
    precondition(app.sendAction(aboutItem.action!, to: aboutItem.target, from: aboutItem))
    aboutMessenger.finish(false)
    precondition(window.reveals == beforeAbout)
    precondition(app.sendAction(aboutItem.action!, to: aboutItem.target, from: aboutItem))
    aboutMessenger.finish(true)
    precondition(window.reveals == beforeAbout + 1 && !window.minimized,
      "Legacy About must restore its containing main window")
    precondition(app.sendAction(aboutItem.action!, to: aboutItem.target, from: aboutItem))
    aboutDelegate.quitPresentation.begin()
    aboutMessenger.finish(true)
    precondition(window.reveals == beforeAbout + 1)
    precondition(app.sendAction(aboutItem.action!, to: aboutItem.target, from: aboutItem))
    precondition(aboutMessenger.requests == 3, "Withdrawn apps must ignore new About requests")

    let multiAboutDelegate = MultiWindowMenuDelegate()
    let multiAboutMessenger = MenuMessenger(channel: "dev.slopbot.bloat/about")
    multiAboutDelegate.quitPresentation.attach(multiAboutMessenger, window: window)
    multiAboutDelegate.attachAboutMenu(multiAboutMessenger)
    aboutItem.target = multiAboutDelegate
    window.minimized = true
    precondition(app.sendAction(aboutItem.action!, to: aboutItem.target, from: aboutItem))
    multiAboutMessenger.finish(true)
    precondition(window.reveals == beforeAbout + 1 && window.minimized,
      "Native About must not reveal main or steal focus")
    precondition(app.sendAction(aboutItem.action!, to: aboutItem.target, from: aboutItem))
    multiAboutDelegate.quitPresentation.begin()
    multiAboutMessenger.finish(true)
    precondition(window.reveals == beforeAbout + 1 && window.minimized)
    precondition(app.sendAction(aboutItem.action!, to: aboutItem.target, from: aboutItem))
    precondition(multiAboutMessenger.requests == 2)

    // Cmd+W follows AppKit's key-window responder chain, rather than naming main.
    let close = try document.nodes(forXPath: "//menuItem[@id='blo-atC-los']").first as! XMLElement
    let closeAction = try close.nodes(forXPath: "connections/action").first as! XMLElement
    precondition(close.attribute(forName: "keyEquivalent")!.stringValue == "w")
    precondition(closeAction.attribute(forName: "selector")!.stringValue == "performClose:")
    precondition(closeAction.attribute(forName: "target")!.stringValue == "-1")
    window.close()
    print("Native Settings/About: menu/Cmd+, legacy restoration, separate-window focus ownership, quit guards and key-window Cmd+W routing passed.")
  }
}
