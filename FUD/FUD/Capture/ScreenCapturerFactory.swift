import CoreGraphics
import Foundation

enum ScreenCapturerFactory {
    static func makeCapturer(displayID: CGDirectDisplayID) -> ScreenCapturing {
#if canImport(ScreenCaptureKit)
        if #available(macOS 12.3, *) { return ScreenCapturerSCKit(displayID: displayID) }
#endif
        return ScreenCapturerCGDisplay(displayID: displayID)
    }
}
