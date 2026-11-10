import Cocoa

@main private enum NativeWindowDriver {
  static func main() {
    let args = CommandLine.arguments
    if args.count == 2 && args[1] == "frontmost" {
      print(NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0)
      return
    }
    if args.count == 3 && args[1] == "activate", let pid = Int32(args[2]),
       let app = NSRunningApplication(processIdentifier: pid) {
      if !app.activate(options: []) { exit(1) }
      return
    }
    exit(2)
  }
}
