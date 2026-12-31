
import Foundation

nonisolated struct DeviceStreamSettings: Codable, Equatable {
    var scaleFactor: Double = 1.0
    var fps: Int = 60
    // In fixed modes: the bitrate the encoder aims for.
    // In auto mode: the upper bound the loop may not exceed.
    var bitrate: Int = 10_000_000
    // Auto: the rate controller moves the target itself instead of holding it.
    var autoBitrate: Bool = false
    var useHiDPI: Bool = true
    // Auto = the best codec the device said it can decode.
    var codec: CodecPreference = .auto
    // How much desktop the virtual display offers, as a multiple of the
    // device's own resolution. Orthogonal to `scaleFactor`: this one changes
    // how much *fits* on the screen (bigger = more room, smaller elements),
    // while scaleFactor only changes how many pixels get encoded. Raising it
    // costs nothing on the device - ScreenCaptureKit scales the larger desktop
    // down to the stream resolution before it is ever encoded.
    var displayScale: Double = 1.0
    // Pinned aspect ratio for the stream. Both nil = "Авто", which means the
    // client's own safe area when it reported one, and the ratio rule when it
    // didn't (see KnownDevice.aspectSource).
    var aspectWidth: Int?
    var aspectHeight: Int?

    static let maxFps = 60

    /// The preset these numbers match, or nil for "Авто"/hand-typed.
    var aspectPreset: (w: Int, h: Int)? {
        guard let w = aspectWidth, let h = aspectHeight else { return nil }
        return AspectRatio.presets.first { $0.w == w && $0.h == h }
    }

    /// The preset this matches, or nil when the user typed their own number.
    var preset: BitratePreset? {
        autoBitrate ? .auto : BitratePreset.matching(bitrate)
    }

    /// Encoded stream size: the device's panel geometry scaled by
    /// `scaleFactor`, and genuinely independent of `displayScale` now.
    ///
    /// It used to be derived from `captureResolution`, which already has
    /// `displayScale` baked in - so a 110% work area quietly encoded 21% more
    /// pixels than the panel can show, on top of costing the device the decode
    /// time for them. ScreenCaptureKit scales the larger desktop into this
    /// buffer instead, which is exactly what the setting's description has
    /// always claimed happens.
    func outputSize(for device: KnownDevice) -> (width: Int, height: Int) {
        let t = device.streamResolution
        return (Int(Double(t.width) * scaleFactor) & ~1, Int(Double(t.height) * scaleFactor) & ~1)
    }

    init() {}

    // Tolerant decoding: files written by older builds carry quality fields
    // that no longer exist, and may lack the new ones.
    private enum CodingKeys: String, CodingKey {
        case scaleFactor, fps, bitrate, autoBitrate, useHiDPI, codec, displayScale
        case aspectWidth, aspectHeight
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        scaleFactor = try c.decodeIfPresent(Double.self, forKey: .scaleFactor) ?? 1.0
        fps = try c.decodeIfPresent(Int.self, forKey: .fps) ?? 60
        bitrate = try c.decodeIfPresent(Int.self, forKey: .bitrate) ?? 10_000_000
        autoBitrate = try c.decodeIfPresent(Bool.self, forKey: .autoBitrate) ?? false
        useHiDPI = try c.decodeIfPresent(Bool.self, forKey: .useHiDPI) ?? true
        // `try?`, not `try`: a codec token this build doesn't know (a file
        // written before the AVC rename) must cost the user their codec
        // choice, not every device stored in the same array.
        codec = (try? c.decode(CodecPreference.self, forKey: .codec)) ?? .auto
        displayScale = try c.decodeIfPresent(Double.self, forKey: .displayScale) ?? 1.0
        aspectWidth = try c.decodeIfPresent(Int.self, forKey: .aspectWidth)
        aspectHeight = try c.decodeIfPresent(Int.self, forKey: .aspectHeight)
    }
}
