import Foundation

// Which encoder produces the video stream. VideoToolbox is the only one:
// the enum stays so a second backend remains a local change.
nonisolated enum EncoderBackend: String, Codable, CaseIterable, Identifiable {
    case videotoolbox  // hardware Media Engine: ~free CPU
    var id: String { rawValue }
    var label: String {
        switch self {
        case .videotoolbox: return "VideoToolbox"
        }
    }
}

// Bitrate is the only quality knob now. VideoToolbox's constant-quality
// property turned out to be useless for AVC (non-monotonic across its
// range, and it disabled DataRateLimits entirely), while AverageBitRate
// tracks its target closely - measured in vt_ratecontrol_test.swift.
nonisolated enum BitratePreset: String, Codable, CaseIterable, Identifiable {
    case low, medium, high, auto
    // Sentinel for "the stored bitrate matches none of the presets" (the
    // user typed their own number). Never offered as a choice - see
    // `selectable` - it only exists so the segmented control in
    // DeviceSettingsView can be pointed at a value that isn't among its
    // options, which is how SwiftUI shows no segment highlighted instead of
    // lying about which preset is active.
    case custom
    var id: String { rawValue }

    var label: String {
        switch self {
        case .low: return String(localized: "Низкий")
        case .medium: return String(localized: "Средний")
        case .high: return String(localized: "Высокий")
        case .auto: return String(localized: "Авто")
        case .custom: return String(localized: "Своё")
        }
    }

    /// nil for .auto (the loop picks the value itself) and .custom (no fixed
    /// value to speak of).
    var bps: Int? {
        switch self {
        case .low: return 1_000_000
        case .medium: return 10_000_000
        case .high: return 30_000_000
        case .auto, .custom: return nil
        }
    }

    /// The presets actually shown as buttons.
    static let selectable: [BitratePreset] = [.low, .medium, .high, .auto]

    static func matching(_ bps: Int) -> BitratePreset? {
        selectable.first { $0.bps == bps }
    }
}

nonisolated enum Bitrate {
    static let minBps = 500_000
    static let maxBps = 100_000_000

    /// Burst guard: a single second may carry 1.5x the average before the
    /// encoder clamps it. Without this a keyframe or a sudden full-screen
    /// change spikes far above the target and overruns the link.
    static func burstCap(for target: Int) -> Int { target * 3 / 2 }

    static func mbpsText(_ bps: Int) -> String {
        String(format: String(localized: "%.1f Мбит/с"), Double(bps) / 1_000_000)
    }
}
