
import CoreGraphics
import Foundation

nonisolated struct KnownDevice: Codable, Identifiable, Equatable {
    let id: String  // deviceUUID from client
    var authToken: String
    /// What the user called this device here. The OS-reported name is not
    /// usable as an identity: since iOS 16 an app without a special entitlement
    /// gets the model back ("iPhone") instead of the name the user typed, so
    /// the default is the model identifier and renaming lives on this side.
    var customName: String?
    /// The name the device calls itself: the Bonjour service name when the
    /// link came from an announcement (the client app lets the user set it
    /// and republishes), or the OS-reported name from the `device` message
    /// for manual connect-by-IP links. Refreshed on every connect.
    var reportedName: String?
    /// Everything the device told us about itself - see PROTOCOL.md §3.
    var info: DeviceInfo
    var settings: DeviceStreamSettings
    var lastConnected: Date

    /// One human-readable name everywhere: the rename the user did here,
    /// then the name the device announced, and only then the raw hardware
    /// model ("iPad2,4"), which is a detail, not a name.
    var name: String { customName ?? reportedName ?? info.model }
    var deviceModel: String { info.model }

    /// Key for the virtual screen. Deliberately built from the model rather
    /// than `name`: renaming a device must not orphan the screen that already
    /// exists under the old key.
    var betterDisplayName: String { "SS-\(id.prefix(8))-\(info.model)" }

    /// Physical size is only used to tell macOS how big the screen is, which
    /// affects nothing we care about - so instead of asking the client for a
    /// diagonal it cannot measure (iOS has no API for it), assume a
    /// Retina-class density and move on.
    static let assumedPPI = 220.0

    var screenDiagonal: Double {
        let s = info.screen
        let px = (Double(s.pixelWidth) * Double(s.pixelWidth)
            + Double(s.pixelHeight) * Double(s.pixelHeight)).squareRoot()
        return max(1, px / Self.assumedPPI)
    }

    /// Which rule produced `streamResolution` - shown in the settings window
    /// so it's clear where the shape came from.
    var aspectSource: AspectSource {
        if let w = settings.aspectWidth, let h = settings.aspectHeight, w > 0, h > 0 {
            return .manual(width: w, height: h)
        }
        if let sa = info.screen.safeArea, !sa.isEmpty { return .safeArea }
        return .rule
    }

    /// Shape the stream and the virtual display are built to, long edge first.
    ///
    /// Starts from the part of the panel the client can actually draw in (the
    /// panel minus its safe area) and then applies whatever the user pinned. A
    /// notched phone's 19.5:9 panel is not a shape anything can usefully be
    /// shown in: the notch eats 44-62pt off each end in landscape and the home
    /// indicator another 21pt off the bottom.
    var streamResolution: (width: Int, height: Int) {
        let usable = info.screen.usablePixels
        let box = (width: max(usable.width, usable.height), height: min(usable.width, usable.height))
        switch aspectSource {
        case .manual(let w, let h): return AspectRatio.inscribe(box, aspect: (w, h))
        case .safeArea: return AspectRatio.even(box)
        case .rule: return AspectRatio.applyRule(box)
        }
    }

    /// Size the virtual display is created at, in points.
    ///
    /// HiDPI halves it because the backing store is then 2x, which is what
    /// makes text sharp. `displayScale` multiplies it to trade element size for
    /// desktop room - it does not touch the encoded stream, so a bigger desktop
    /// costs the device nothing.
    var displayResolution: (width: Int, height: Int) {
        let t = streamResolution
        let divisor = settings.useHiDPI ? 2.0 : 1.0
        let w = Int(Double(t.width) / divisor * settings.displayScale) & ~1
        let h = Int(Double(t.height) / divisor * settings.displayScale) & ~1
        return (max(2, w), max(2, h))
    }

    // Derived from `displayResolution` (the *rounded* shape), not
    // `streamResolution` directly - the two used to disagree whenever HiDPI
    // halving left an odd dimension (`& ~1` rounds it down), which sent
    // BetterDisplay's create() an aspect ("this canvas is 667:375") that
    // didn't match the resolution point ("but make it exactly 666x374",
    // whose actual aspect is 333:187) in the same call.
    var aspectRatio: (width: Int, height: Int) {
        let t = displayResolution
        let g = max(1, gcd(t.width, t.height))
        return (t.width / g, t.height / g)
    }

    /// Actual pixel size of the virtual display's backing store - not the
    /// same as `streamResolution` when HiDPI halving rounds an odd dimension
    /// down (see `aspectRatio`'s comment). Capture must ask ScreenCaptureKit
    /// for exactly this size, and it is also the pixel half of the point/pixel
    /// pair CGVirtualDisplay wants.
    var captureResolution: (width: Int, height: Int) {
        let d = displayResolution
        let mult = settings.useHiDPI ? 2 : 1
        return (d.width * mult, d.height * mult)
    }

    init(id: String, authToken: String = Self.generateToken(), customName: String? = nil,
         reportedName: String? = nil,
         info: DeviceInfo, settings: DeviceStreamSettings = DeviceStreamSettings(),
         lastConnected: Date = Date()) {
        self.id = id; self.authToken = authToken; self.customName = customName
        self.reportedName = reportedName
        self.info = info; self.settings = settings; self.lastConnected = lastConnected
    }

    static func generateToken() -> String {
        (0..<32).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
    }

    static func == (l: KnownDevice, r: KnownDevice) -> Bool { l.id == r.id }
}

nonisolated private func gcd(_ a: Int, _ b: Int) -> Int { b == 0 ? a : gcd(b, a % b) }
