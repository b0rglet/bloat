import Cocoa

struct DesktopCredentialsConfiguration {
  let enabled: Bool
  let dark: Bool
  let fontSize: CGFloat
  let background: NSColor
  let text: NSColor
  let border: NSColor
  let accent: NSColor
  let usernameLabel: String
  let passwordLabel: String

  init?(_ args: [String: Any]) {
    func color(_ key: String) -> NSColor? {
      guard let number = args[key] as? NSNumber,
        CFGetTypeID(number) != CFBooleanGetTypeID(),
        number.doubleValue.isFinite, number.doubleValue >= 0,
        number.doubleValue <= 4294967295,
        number.doubleValue.rounded() == number.doubleValue else { return nil }
      let value = number.uint32Value
      return NSColor(srgbRed: CGFloat((value >> 16) & 255) / 255,
        green: CGFloat((value >> 8) & 255) / 255, blue: CGFloat(value & 255) / 255,
        alpha: CGFloat((value >> 24) & 255) / 255)
    }
    guard let enabled = args["enabled"] as? Bool, let dark = args["dark"] as? Bool,
      let fontSize = args["fontSize"] as? NSNumber,
      CFGetTypeID(fontSize) != CFBooleanGetTypeID(),
      fontSize.doubleValue.isFinite, (8...72).contains(fontSize.doubleValue),
      let background = color("backgroundColor"), let text = color("textColor"),
      let border = color("borderColor"), let accent = color("accentColor"),
      let usernameLabel = args["usernameLabel"] as? String,
      let passwordLabel = args["passwordLabel"] as? String else { return nil }
    self.enabled = enabled; self.dark = dark; self.fontSize = CGFloat(fontSize.doubleValue)
    self.background = background; self.text = text; self.border = border; self.accent = accent
    self.usernameLabel = usernameLabel; self.passwordLabel = passwordLabel
  }
}

private final class DesktopCredentialFieldSurface: NSView {
  weak var field: NSTextField?
  override func mouseDown(with event: NSEvent) {
    guard let field = field, field.isEnabled else { return }
    window?.makeFirstResponder(field)
  }
}

private final class DesktopCredentialUsernameField: NSTextField {
  var onFocus: (() -> Void)?
  override func becomeFirstResponder() -> Bool {
    let accepted = super.becomeFirstResponder()
    if accepted { onFocus?() }
    return accepted
  }
}

private final class DesktopCredentialPasswordField: NSSecureTextField {
  var onFocus: (() -> Void)?
  override func becomeFirstResponder() -> Bool {
    let accepted = super.becomeFirstResponder()
    if accepted { onFocus?() }
    return accepted
  }
}

/// The actual login fields are AppKit controls. Their content types and normal
/// field editors let macOS own Password AutoFill and any authentication it needs.
/// This view does not enumerate credentials, inspect the clipboard, or save them.
final class DesktopCredentialsView: NSView, NSTextFieldDelegate {
  let username: NSTextField = DesktopCredentialUsernameField()
  let password: NSSecureTextField = DesktopCredentialPasswordField()
  private let usernameLabel = NSTextField(labelWithString: "")
  private let passwordLabel = NSTextField(labelWithString: "")
  private let usernameSurface = DesktopCredentialFieldSurface()
  private let passwordSurface = DesktopCredentialFieldSurface()
  private var configuration: DesktopCredentialsConfiguration
  private(set) var revision = 0
  private(set) var disposed = false
  private var resetting = false
  private var focusedField: String?
  private let editors = NSHashTable<NSText>.weakObjects()
  private var closeObserver: NSObjectProtocol?
  private weak var observedWindow: NSWindow?
  weak var flutterView: NSView?
  var flutterViewForWindow: ((NSWindow) -> NSView?)?
  var sendEvent: ((String, [String: Any]) -> Void)?
  var onDispose: (() -> Void)?
  // Retain the transport for precisely the lifetime of the platform view.
  var transport: AnyObject?

  init(configuration: DesktopCredentialsConfiguration) {
    self.configuration = configuration
    super.init(frame: NSRect(x: 0, y: 0, width: 300, height: 132))
    username.contentType = .username
    password.contentType = .password
    username.nextKeyView = password
    (username as? DesktopCredentialUsernameField)?.onFocus = { [weak self] in self?.reportFocus("username") }
    (password as? DesktopCredentialPasswordField)?.onFocus = { [weak self] in self?.reportFocus("password") }
    for (field, label, surface) in [(username, usernameLabel, usernameSurface),
                                   (password, passwordLabel, passwordSurface)] {
      field.delegate = self
      field.isBezeled = false
      field.isBordered = false
      field.drawsBackground = false
      field.focusRingType = .none
      field.usesSingleLineMode = true
      field.cell?.isScrollable = true
      label.lineBreakMode = .byTruncatingTail
      label.setAccessibilityElement(false)
      surface.field = field
      surface.wantsLayer = true
      surface.layer?.cornerRadius = 5
      surface.layer?.borderWidth = 1
      addSubview(label)
      addSubview(surface)
      surface.addSubview(field)
    }
    configure(configuration)
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
  override var isFlipped: Bool { true }
  override var acceptsFirstResponder: Bool { !disposed && configuration.enabled }
  override func becomeFirstResponder() -> Bool { focus("username") }

  override func layout() {
    super.layout()
    // Shared with the Flutter wrapper: 4px inset, 54px rows, 16px row gap.
    for (index, entry) in [(username, usernameLabel, usernameSurface),
                           (password, passwordLabel, passwordSurface)].enumerated() {
      let (field, label, surface) = entry
      let top = CGFloat(4 + index * 70)
      label.frame = NSRect(x: 0, y: top, width: bounds.width, height: 18)
      surface.frame = NSRect(x: 0, y: top + 22, width: bounds.width, height: 32)
      let height = min(28, max(18, field.intrinsicContentSize.height))
      field.frame = NSRect(x: 8, y: (32 - height) / 2, width: max(0, bounds.width - 16), height: height)
    }
  }

  func configure(_ value: DesktopCredentialsConfiguration) {
    guard !disposed else { return }
    if !value.enabled { blur() }
    configuration = value
    appearance = NSAppearance(named: value.dark ? .darkAqua : .aqua)
    for (field, label, title, surface) in [
      (username, usernameLabel, value.usernameLabel, usernameSurface),
      (password, passwordLabel, value.passwordLabel, passwordSurface),
    ] {
      field.isEnabled = value.enabled
      field.font = .systemFont(ofSize: value.fontSize)
      field.textColor = value.text
      field.setAccessibilityLabel(title)
      label.stringValue = title
      label.font = .systemFont(ofSize: value.fontSize)
      label.textColor = value.text
      surface.alphaValue = value.enabled ? 1 : 0.55
      surface.layer?.backgroundColor = value.background.cgColor
    }
    updateFocusBorder()
    needsLayout = true
  }

  static func values(_ args: [String: Any]) -> (String, String, Int)? {
    guard let username = args["username"] as? String, let password = args["password"] as? String,
      let revision = args["revision"] as? NSNumber,
      CFGetTypeID(revision) != CFBooleanGetTypeID(), revision.doubleValue.isFinite,
      revision.doubleValue >= 0, revision.doubleValue <= 9007199254740991,
      revision.doubleValue.rounded() == revision.doubleValue else { return nil }
    return (username, password, revision.intValue)
  }

  func setValues(username usernameValue: String, password passwordValue: String, revision: Int) {
    guard !disposed, revision >= self.revision else { return }
    resetting = true
    defer { resetting = false }
    self.revision = revision
    for (field, value) in [(username, usernameValue), (password, passwordValue)] {
      field.stringValue = value
      if let editor = field.currentEditor() {
        remember(editor)
        let selection = editor.selectedRange
        editor.string = value
        editor.selectedRange = NSRange(location: min(selection.location, value.utf16.count), length: 0)
        editor.undoManager?.removeAllActions()
      }
    }
  }

  private func liveValue(_ field: NSTextField) -> String { field.currentEditor()?.string ?? field.stringValue }
  private func values() -> [String: Any] {
    ["username": liveValue(username), "password": liveValue(password), "revision": revision]
  }

  func read() -> [String: Any]? {
    guard !disposed else { return nil }
    // Validate the active field editor without resigning it. This captures both
    // fields after paired AutoFill while preserving the caret and first responder.
    for field in [username, password] {
      if let editor = field.currentEditor() { remember(editor); field.validateEditing() }
    }
    return values()
  }

  @discardableResult func focus(_ name: String) -> Bool {
    guard !disposed, configuration.enabled, let field = field(named: name) else { return false }
    if field.currentEditor() != nil { return true }
    return window?.makeFirstResponder(field) ?? false
  }

  func blur() {
    guard username.currentEditor() != nil || password.currentEditor() != nil else { return }
    _ = read()
    let root = window.flatMap { flutterViewForWindow?($0) } ?? flutterView
    if let view = root, view.window === window { window?.makeFirstResponder(view) }
    else { window?.makeFirstResponder(nil) }
    reportFocus(nil)
  }

  private func field(named name: String) -> NSTextField? {
    name == "username" ? username : name == "password" ? password : nil
  }
  private func name(of control: AnyObject?) -> String? {
    control === username ? "username" : control === password ? "password" : nil
  }
  private func remember(_ editor: NSText) { editors.add(editor) }

  func controlTextDidBeginEditing(_ notification: Notification) {
    guard !disposed, let field = notification.object as? NSTextField, let name = name(of: field) else { return }
    if let editor = notification.userInfo?["NSFieldEditor"] as? NSText ?? field.currentEditor() {
      remember(editor)
      if let textView = editor as? NSTextView {
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
      }
    }
    reportFocus(name)
  }

  func controlTextDidChange(_ notification: Notification) {
    guard !disposed, !resetting, configuration.enabled else { return }
    // An AutoFill operation may update both fields. Always send the pair, and
    // leave final field-editor validation to the explicit read before sign-in.
    sendEvent?("changed", values())
  }

  func controlTextDidEndEditing(_ notification: Notification) {
    guard !disposed, !resetting else { return }
    sendEvent?("changed", values())
    DispatchQueue.main.async { [weak self] in
      guard let self = self, !self.disposed else { return }
      if self.username.currentEditor() == nil && self.password.currentEditor() == nil { self.reportFocus(nil) }
    }
  }

  func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
    guard !disposed, configuration.enabled, let name = name(of: control) else { return false }
    switch selector {
    case #selector(NSResponder.insertNewline(_:)):
      sendEvent?("submit", [:]); return true
    case #selector(NSResponder.insertTab(_:)):
      if name == "username" { return focus("password") }
      blur(); sendEvent?("traverse", ["direction": "next"]); return true
    case #selector(NSResponder.insertBacktab(_:)):
      if name == "password" { return focus("username") }
      blur(); sendEvent?("traverse", ["direction": "previous"]); return true
    default: return false
    }
  }

  private func reportFocus(_ name: String?) {
    guard focusedField != name else { return }
    focusedField = name
    updateFocusBorder()
    sendEvent?("focusChanged", ["field": name as Any? ?? NSNull()])
  }

  private func updateFocusBorder() {
    usernameSurface.layer?.borderColor = (focusedField == "username" ? configuration.accent : configuration.border).cgColor
    passwordSurface.layer?.borderColor = (focusedField == "password" ? configuration.accent : configuration.border).cgColor
  }

  override func viewWillMove(toWindow newWindow: NSWindow?) {
    if let oldWindow = window, oldWindow !== newWindow { suspendEditing() }
    super.viewWillMove(toWindow: newWindow)
    // Flutter temporarily detaches unpainted platform views during scrolling
    // and clipping. Keep one weakly bound host observer across that culling so
    // a real window close still clears a credential view while it is offscreen.
    if !disposed, let newWindow = newWindow, newWindow !== observedWindow {
      if let observer = closeObserver { NotificationCenter.default.removeObserver(observer) }
      observedWindow = newWindow
      closeObserver = NotificationCenter.default.addObserver(
        forName: NSWindow.willCloseNotification, object: newWindow, queue: .main
      ) { [weak self] _ in self?.clear() }
    }
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    guard !disposed, window != nil else { return }
    // The Flutter proxy may still own logical focus after compositor culling.
    // Let that current owner decide whether to restore native focus; this view
    // must not steal focus if the user moved elsewhere while it was detached.
    sendEvent?("attached", [:])
  }

  private func suspendEditing() {
    guard !disposed else { clear(); return }
    _ = read()
    let usernameValue = username.stringValue, passwordValue = password.stringValue
    reportFocus(nil)
    // Commit before releasing the old window's shared field editor, then wipe
    // its buffers and undo history. The same platform view owns the values
    // throughout temporary removal and later reattachment by the compositor.
    clear()
    username.stringValue = usernameValue
    password.stringValue = passwordValue
  }

  func clear() {
    resetting = true
    defer { resetting = false }
    for field in [username, password] { if let editor = field.currentEditor() { remember(editor) } }
    // A window reuses its field editor. Never clear an editor now belonging to
    // another control, such as the homeserver field or a different platform view.
    let owned = editors.allObjects.filter { editor in
      let delegate = editor.delegate as AnyObject?
      return delegate == nil || delegate === username || delegate === password
    }
    if username.currentEditor() != nil || password.currentEditor() != nil { window?.makeFirstResponder(nil) }
    username.abortEditing(); password.abortEditing()
    for editor in owned { editor.string = ""; editor.undoManager?.removeAllActions() }
    editors.removeAllObjects()
    username.stringValue = ""; password.stringValue = ""
    focusedField = nil
    updateFocusBorder()
  }

  func dispose() {
    guard !disposed else { return }
    disposed = true
    sendEvent = nil
    clear()
    username.delegate = nil; password.delegate = nil
    username.isEnabled = false; password.isEnabled = false
    if let observer = closeObserver { NotificationCenter.default.removeObserver(observer); closeObserver = nil }
    observedWindow = nil
    onDispose?(); onDispose = nil; transport = nil
  }

  deinit { dispose() }
}
