// 输出所有空间里 layer 0 的窗口：id \t pid \t alpha \t width \t height
// Hammerspoon 的 hs.window.list 只给当前可见的窗口，这里用 optionAll 补上其他空间的。
import CoreGraphics
import Foundation
let infos = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
var out = ""
for w in infos {
    guard (w[kCGWindowLayer as String] as? Int) == 0 else { continue }
    let id = w[kCGWindowNumber as String] as? Int ?? 0
    let pid = w[kCGWindowOwnerPID as String] as? Int ?? 0
    let alpha = (w[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1
    let b = w[kCGWindowBounds as String] as? [String: Any] ?? [:]
    let wd = (b["Width"] as? NSNumber)?.intValue ?? 0
    let ht = (b["Height"] as? NSNumber)?.intValue ?? 0
    out += "\(id)\t\(pid)\t\(alpha)\t\(wd)\t\(ht)\n"
}
FileHandle.standardOutput.write(out.data(using: .utf8)!)
