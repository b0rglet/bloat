import Cocoa

private final class CredentialTestRoot: NSView {
  override var acceptsFirstResponder: Bool { true }
}

@main struct InlineCredentialsTests {
  static func main() {
    let application = NSApplication.shared
    application.setActivationPolicy(.prohibited)
    let host = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 400, height: 300),
      styleMask: [.titled], backing: .buffered, defer: true)
    let root = CredentialTestRoot(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
    host.contentView = root
    let args: [String: Any] = [
      "enabled": true, "dark": true, "fontSize": 13,
      "backgroundColor": 0xff202020, "textColor": 0xffeeeeee,
      "borderColor": 0xff555555, "accentColor": 0xff4488ff,
      "usernameLabel": "Username", "passwordLabel": "Password",
    ]
    let configuration = DesktopCredentialsConfiguration(args)!
    func makeView() -> DesktopCredentialsView {
      let view = DesktopCredentialsView(configuration: configuration)
      view.flutterView = root
      root.addSubview(view)
      view.layoutSubtreeIfNeeded()
      return view
    }
    func assertPair(_ value: [String: Any]?, _ username: String, _ password: String, revision: Int) {
      precondition(value?["username"] as? String == username)
      precondition(value?["password"] as? String == password)
      precondition(value?["revision"] as? Int == revision)
    }
    func edit(_ view: DesktopCredentialsView, _ field: NSTextField, _ value: String) -> NSTextView {
      let name = field === view.username ? "username" : "password"
      precondition(view.focus(name))
      guard let editor = field.currentEditor() as? NSTextView else { preconditionFailure("Expected hidden field editor") }
      editor.string = value
      view.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
      return editor
    }
    func cleared(_ view: DesktopCredentialsView) {
      precondition(view.username.stringValue.isEmpty && view.password.stringValue.isEmpty)
    }

    // Hidden synthetic controls only: never order a window onscreen, make it
    // key, activate the application, or invoke AutoFill/Passwords menus.
    let view = makeView()
    var events: [(String, [String: Any])] = []
    view.sendEvent = { events.append(($0, $1)) }
    precondition(view.username.contentType == .username && view.password.contentType == .password)
    precondition(view.username.isAutomaticTextCompletionEnabled == NSTextField().isAutomaticTextCompletionEnabled)
    precondition(view.password.isAutomaticTextCompletionEnabled == NSSecureTextField().isAutomaticTextCompletionEnabled)
    precondition(view.username.nextKeyView === view.password)
    precondition(view.username.accessibilityLabel() == "Username" && view.password.accessibilityLabel() == "Password")
    precondition(view.frame.height == 132)
    view.setValues(username: "fixture-user", password: "fixture-password", revision: 1)
    assertPair(view.read(), "fixture-user", "fixture-password", revision: 1)

    let usernameEditor = edit(view, view.username, "fixture-typed-user")
    usernameEditor.selectedRange = NSRange(location: 7, length: 3)
    let responder = host.firstResponder
    assertPair(view.read(), "fixture-typed-user", "fixture-password", revision: 1)
    precondition(host.firstResponder === responder, "Snapshot must preserve the active native field")
    precondition(usernameEditor.selectedRange == NSRange(location: 7, length: 3), "Snapshot must preserve the caret")
    precondition(view.focus("username") && host.firstResponder === responder,
      "Repeated logical focus must not replace the current editor")
    precondition(events.contains { $0.0 == "focusChanged" && $0.1["field"] as? String == "username" })
    precondition(view.control(view.username, textView: usernameEditor, doCommandBy: #selector(NSResponder.insertTab(_:))))
    guard let passwordEditor = view.password.currentEditor() as? NSTextView else { preconditionFailure("Tab must enter password") }
    precondition(events.contains { $0.0 == "focusChanged" && $0.1["field"] as? String == "password" })

    // Simulate a provider changing both native controls. One change event and
    // the explicit snapshot must both include the final pair.
    view.username.stringValue = "fixture-paired-user"
    passwordEditor.string = "fixture-paired-password"
    view.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: view.password))
    assertPair(events.last?.1, "fixture-paired-user", "fixture-paired-password", revision: 1)
    precondition(!events.contains { $0.0 == "submit" }, "Filling fields must never submit the login")
    assertPair(view.read(), "fixture-paired-user", "fixture-paired-password", revision: 1)
    precondition(view.password.stringValue == "fixture-paired-password", "Explicit snapshot must commit the field editor")

    var changedStyle = args
    changedStyle["dark"] = false
    changedStyle["fontSize"] = 14
    view.configure(DesktopCredentialsConfiguration(changedStyle)!)
    assertPair(view.read(), "fixture-paired-user", "fixture-paired-password", revision: 1)
    precondition(view.password.currentEditor() === passwordEditor, "Theme updates must preserve native editing")
    precondition(view.control(view.password, textView: passwordEditor, doCommandBy: #selector(NSResponder.insertNewline(_:))))
    precondition(events.last?.0 == "submit")
    precondition(view.control(view.password, textView: passwordEditor, doCommandBy: #selector(NSResponder.insertBacktab(_:))))
    precondition(view.username.currentEditor() != nil)
    precondition(view.control(view.username, textView: usernameEditor, doCommandBy: #selector(NSResponder.insertBacktab(_:))))
    precondition(events.last?.0 == "traverse" && events.last?.1["direction"] as? String == "previous")
    precondition(host.firstResponder === root)
    precondition(view.focus("password"))
    precondition(view.control(view.password, textView: passwordEditor, doCommandBy: #selector(NSResponder.insertTab(_:))))
    precondition(events.last?.0 == "traverse" && events.last?.1["direction"] as? String == "next")

    _ = edit(view, view.password, "fixture-disable-password")
    var disabled = args; disabled["enabled"] = false
    view.configure(DesktopCredentialsConfiguration(disabled)!)
    precondition(!view.username.isEnabled && !view.password.isEnabled && !view.focus("username"))
    precondition(host.firstResponder === root)
    let beforeDisabledEdit = events.count
    view.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: view.password))
    precondition(events.count == beforeDisabledEdit)
    view.configure(configuration)

    view.setValues(username: "fixture-new-user", password: "fixture-new-password", revision: 3)
    view.setValues(username: "fixture-stale-user", password: "fixture-stale-password", revision: 2)
    assertPair(view.read(), "fixture-new-user", "fixture-new-password", revision: 3)
    let clearingEditor = edit(view, view.password, "fixture-editor-secret")
    let undoTarget = NSObject()
    clearingEditor.undoManager?.registerUndo(withTarget: undoTarget) { _ in }
    view.setValues(username: "", password: "", revision: 4)
    precondition(clearingEditor.string.isEmpty && clearingEditor.undoManager?.canUndo != true)
    assertPair(view.read(), "", "", revision: 4)

    _ = edit(view, view.password, "fixture-disposed-secret")
    clearingEditor.undoManager?.registerUndo(withTarget: undoTarget) { _ in }
    var disposalCount = 0
    view.onDispose = { disposalCount += 1 }
    view.dispose(); view.dispose()
    cleared(view)
    precondition(clearingEditor.string.isEmpty && clearingEditor.undoManager?.canUndo != true)
    precondition(disposalCount == 1 && view.read() == nil && !view.focus("password"))
    let afterDisposal = events.count
    view.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: view.password))
    precondition(events.count == afterDisposal)

    let detached = makeView()
    var attachmentEvents: [(String, [String: Any])] = []
    detached.sendEvent = { attachmentEvents.append(($0, $1)) }
    detached.setValues(username: "fixture-detached-user", password: "fixture-before-edit", revision: 5)
    let detachedEditor = edit(detached, detached.password, "fixture-detached-secret")
    detachedEditor.undoManager?.registerUndo(withTarget: undoTarget) { _ in }
    detached.removeFromSuperview()
    precondition(attachmentEvents.last?.0 == "focusChanged" && attachmentEvents.last?.1["field"] is NSNull)
    assertPair(detached.read(), "fixture-detached-user", "fixture-detached-secret", revision: 5)
    precondition(detachedEditor.string.isEmpty && detachedEditor.undoManager?.canUndo != true,
      "Temporary culling must release the old editor's buffers and undo history")
    root.addSubview(detached)
    precondition(attachmentEvents.last?.0 == "attached")
    precondition(detached.username.currentEditor() == nil && detached.password.currentEditor() == nil,
      "Reattachment must let Flutter decide whether this view still owns logical focus")
    assertPair(detached.read(), "fixture-detached-user", "fixture-detached-secret", revision: 5)
    precondition(detached.focus("password"))
    precondition(detached.password.currentEditor()?.string == "fixture-detached-secret")
    detached.removeFromSuperview()
    NotificationCenter.default.post(name: NSWindow.willCloseNotification, object: host)
    cleared(detached)
    root.addSubview(detached)
    assertPair(detached.read(), "", "", revision: 5)
    detached.setValues(username: "fixture-final-user", password: "fixture-final-secret", revision: 6)
    detached.removeFromSuperview()
    detached.dispose()
    cleared(detached)
    let eventsAfterDetachedDisposal = attachmentEvents.count
    root.addSubview(detached)
    precondition(attachmentEvents.count == eventsAfterDetachedDisposal,
      "Disposed views cannot request focus restoration on a later attachment")

    let moved = makeView()
    moved.setValues(username: "fixture-moved-user", password: "fixture-moved-secret", revision: 7)
    let replacementHost = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 400, height: 300),
      styleMask: [.titled], backing: .buffered, defer: true)
    moved.removeFromSuperview()
    replacementHost.contentView = moved
    NotificationCenter.default.post(name: NSWindow.willCloseNotification, object: host)
    assertPair(moved.read(), "fixture-moved-user", "fixture-moved-secret", revision: 7)
    NotificationCenter.default.post(name: NSWindow.willCloseNotification, object: replacementHost)
    cleared(moved)
    moved.dispose()
    let closed = makeView()
    let closedEditor = edit(closed, closed.password, "fixture-closed-secret")
    NotificationCenter.default.post(name: NSWindow.willCloseNotification, object: host)
    cleared(closed)
    precondition(closedEditor.string.isEmpty)

    let foreignSafe = makeView()
    let previousEditor = edit(foreignSafe, foreignSafe.password, "fixture-old-secret")
    let foreign = NSTextField(frame: NSRect(x: 0, y: 200, width: 200, height: 24))
    root.addSubview(foreign)
    precondition(host.makeFirstResponder(foreign))
    let foreignEditor = foreign.currentEditor()!
    foreignEditor.string = "fixture-unrelated-edit"
    foreignSafe.dispose()
    precondition(foreignEditor.string == "fixture-unrelated-edit", "Disposal must not erase another field's shared editor")
    // AppKit is free to use separate editors for secure and ordinary fields.
    if previousEditor !== foreignEditor { precondition(previousEditor.string.isEmpty) }

    let settingsWindow = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 400, height: 300),
      styleMask: [.titled], backing: .buffered, defer: true)
    let settingsRoot = CredentialTestRoot(frame: root.bounds)
    settingsWindow.contentView = settingsRoot
    let settingsCredentials = DesktopCredentialsView(configuration: configuration)
    settingsCredentials.flutterView = root // A registrar's legacy primary view must not win.
    settingsCredentials.flutterViewForWindow = { [weak settingsWindow, weak settingsRoot] window in
      window === settingsWindow ? settingsRoot : nil
    }
    settingsRoot.addSubview(settingsCredentials)
    let primaryResponder = host.firstResponder
    _ = edit(settingsCredentials, settingsCredentials.password, "fixture-secondary-password")
    settingsCredentials.blur()
    precondition(settingsWindow.firstResponder === settingsRoot,
      "Native fields must return focus to their actual Flutter window")
    precondition(host.firstResponder === primaryResponder,
      "Secondary native field traversal must not touch the main window")
    precondition(!settingsWindow.isVisible && !settingsWindow.isKeyWindow)
    settingsCredentials.dispose()

    for key in ["backgroundColor", "textColor", "borderColor", "accentColor"] {
      var invalid = args; invalid[key] = -1
      precondition(DesktopCredentialsConfiguration(invalid) == nil)
      invalid[key] = true
      precondition(DesktopCredentialsConfiguration(invalid) == nil)
    }
    var invalid = args; invalid["fontSize"] = Double.infinity
    precondition(DesktopCredentialsConfiguration(invalid) == nil)
    for revision: Any in [-1, 0.5, true, Double.infinity] {
      precondition(DesktopCredentialsView.values(["username": "", "password": "", "revision": revision]) == nil)
    }
    precondition(!host.isVisible && !host.isKeyWindow)
    print("Native inline credentials: hidden fields, paired snapshots, focus, traversal and secret cleanup passed.")
  }
}
