
import CoreGraphics
import Foundation

struct DisplayInfo {
    let id: CGDirectDisplayID
    let logicalWidth: Int, logicalHeight: Int
    let pixelWidth: Int, pixelHeight: Int
    let scaleFactor: Double
    let isMain: Bool

    var name: String {
        let s = scaleFactor > 1 ? " @\(Int(scaleFactor))x" : ""
        let lbl = "\(pixelWidth)x\(pixelHeight)\(s)"
        return isMain ? "Main (\(lbl)) #\(id)" : "Display (\(lbl)) #\(id)"
    }

    static func allDisplays() -> [DisplayInfo] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        CGGetActiveDisplayList(UInt32(ids.count), &ids, &count)
        return (0..<Int(count)).compactMap { displayInfo(for: ids[$0]) }
    }

    static func displayInfo(for id: CGDirectDisplayID) -> DisplayInfo? {
        guard let mode = CGDisplayCopyDisplayMode(id) else { return nil }
        let sf: Double = mode.width > 0 ? Double(mode.pixelWidth) / Double(mode.width) : 1.0
        return DisplayInfo(id: id, logicalWidth: mode.width, logicalHeight: mode.height,
                           pixelWidth: mode.pixelWidth, pixelHeight: mode.pixelHeight,
                           scaleFactor: sf, isMain: id == CGMainDisplayID())
    }
}
