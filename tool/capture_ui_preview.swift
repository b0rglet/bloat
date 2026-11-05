import Cocoa
import CoreGraphics
let input=CommandLine.arguments
if input.count != 2 {exit(2)}
guard let pid=Int32(input[1]), let app=NSRunningApplication(processIdentifier:pid) else {exit(3)}
app.activate(options:[.activateAllWindows,.activateIgnoringOtherApps])
Thread.sleep(forTimeInterval:0.5)
let windows=CGWindowListCopyWindowInfo([.optionOnScreenOnly,.excludeDesktopElements],kCGNullWindowID) as? [[String:Any]] ?? []
for window in windows where window[kCGWindowOwnerPID as String] as? Int32 == pid && window[kCGWindowLayer as String] as? Int == 0 {
 if let number=window[kCGWindowNumber as String] as? Int {print(number);exit(0)}
}
exit(4)
