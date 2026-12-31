
import CoreGraphics
import Foundation

nonisolated struct StreamSettings {
    var displayID: CGDirectDisplayID = 0
    var scaleFactor: Double = 1.0
    var fps: Int = 60
    var bitrate: Int = 16_000_000
    var nativeWidth: Int = 0
    var nativeHeight: Int = 0

    // Auto: the rate controller moves `bitrate` itself; otherwise `bitrate`
    // is fixed and only the burst/network ceiling below moves.
    var autoBitrate: Bool = false
    // Current DataRateLimits ceiling, bits per second (converted to bytes at
    // the encoder boundary).
    var capBps: Int = 15_000_000
    // Resolved at pipeline start (global policy + link type + CPU load).
    var backend: EncoderBackend = .videotoolbox
    // Chosen per-device from what the client said it can decode (see
    // VideoCodec.preferred): AVC unless the device has nothing but HEVC.
    var codec: VideoCodec = .avc

    var outputWidth: Int { Int(Double(nativeWidth) * scaleFactor) & ~1 }
    var outputHeight: Int { Int(Double(nativeHeight) * scaleFactor) & ~1 }

    func validate() -> String? {
        if displayID == 0 { return "No display selected" }
        if nativeWidth <= 0 || nativeHeight <= 0 { return "Invalid display dimensions" }
        if outputWidth <= 0 || outputHeight <= 0 { return "Invalid output dimensions" }
        return nil
    }
}
