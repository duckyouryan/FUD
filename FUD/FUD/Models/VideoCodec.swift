import Foundation

// Which codec the server hands a given client. The client only *decodes*, and
// it now tells us what it can decode (PROTOCOL.md §3) - the server used to
// infer this from a model table, which was wrong for anything not in it.
//
// AVC/HEVC, one naming everywhere: in the enums, in the UI, and on the wire
// (`codec` in CONFIG, the `decode` keys in HELLO). The tokens used to be
// "h264"/"hevc" - a client built before that change talks to nothing.
nonisolated enum VideoCodec: String, Codable, CaseIterable {
    case avc
    case hevc

    /// Token used on the CONFIG wire line ("h264" / "hevc").
    var wireValue: String { rawValue }

    var label: String {
        switch self {
        case .avc: return "AVC"
        case .hevc: return "HEVC"
        }
    }

    /// What "Авто" means: AVC whenever the device has it.
    ///
    /// It used to prefer HEVC for the ~10-15% bitrate saving, and that is a bad
    /// default: a device can report HEVC and then fail to show it. AVC is the
    /// one every decoder actually handles; HEVC is worth having as an explicit
    /// choice, not as what a device gets by surprise.
    /// HEVC is still the answer for a device that reported nothing else.
    static func preferred(for codecs: DeviceCodecs) -> VideoCodec {
        codecs.avc ? .avc : .hevc
    }
}

// What the user picked in the settings window. `.auto` is the default and
// resolves from what the device says it can decode; the explicit cases are an
// override - forcing HEVC onto a device whose decode is software is a
// legitimate thing to try, so nothing here prevents it.
//
// The settings window only offers this when the device reported more than one
// decoder: there is nothing to choose otherwise, and a control for something
// that cannot be chosen is worse than no control.
nonisolated enum CodecPreference: String, Codable, CaseIterable, Identifiable {
    case auto
    case avc
    case hevc
    var id: String { rawValue }

    var label: String {
        switch self {
        case .auto: return "Авто"
        case .avc: return "AVC"
        case .hevc: return "HEVC"
        }
    }

    /// The concrete codec this preference means for a given device.
    func resolve(for codecs: DeviceCodecs) -> VideoCodec {
        switch self {
        case .auto: return VideoCodec.preferred(for: codecs)
        case .avc: return .avc
        case .hevc: return .hevc
        }
    }

    /// The preference for a codec the device already resolved to.
    static func forCodec(_ c: VideoCodec) -> CodecPreference {
        switch c {
        case .avc: return .avc
        case .hevc: return .hevc
        }
    }
}
