import Foundation

/// What a client says about itself in `hello` - see PROTOCOL.md §3.
///
/// Every number here is measured by the device. The server keeps no model
/// table and derives nothing from the model string: it used to look the panel
/// up because the client's own measurement was unreliable in iOS compatibility
/// mode, but a client that reports `nativeBounds` (iOS 8+) and its safe area
/// knows strictly more about its screen than any table could.
nonisolated struct DeviceInfo: Codable, Equatable {
  /// Stable device identity. Redundant when the link came from an mDNS
  /// announcement (the TXT record already gave us it), but the only way a
  /// manual connect-by-IP link can tell us who it is. Old clients omit it.
  var uuid: String?
  /// Name as the OS reports it. On iOS 16+ without a special entitlement this
  /// is just the model ("iPhone"), not what the user typed in Settings - hence
  /// `KnownDevice.customName`, which is what actually gets displayed.
  var name: String
  var platform: String  // "ios"
  var os: String
  var model: String
  var manufacturer: String?
  var screen: DeviceScreen
  var decode: DeviceCodecs

  /// Placeholder for a device we know only by UUID (a link that dropped before
  /// its hello, or a stored file from a build that predates this format).
  static func unknown(model: String = "unknown") -> DeviceInfo {
    DeviceInfo(
      uuid: nil, name: model, platform: "unknown", os: "", model: model, manufacturer: nil,
      screen: DeviceScreen(
        pixelWidth: 1334, pixelHeight: 750, pointWidth: 667, pointHeight: 375,
        uiPixelWidth: nil, uiPixelHeight: nil, scale: 2, maxFps: 60, safeArea: nil),
      decode: DeviceCodecs())
  }
}

/// All sizes are given in LANDSCAPE, long edge first - the orientation the
/// client actually displays in.
nonisolated struct DeviceScreen: Codable, Equatable {
  var pixelWidth: Int
  var pixelHeight: Int
  var pointWidth: Int
  var pointHeight: Int
  /// What the UI layer thinks the size is (`bounds * scale` on iOS). Differs
  /// from the physical panel when the app runs in iOS compatibility mode - a
  /// build without a launch storyboard, where an iPhone XS reports itself as
  /// an iPhone 8. Diagnostic only; nothing is computed from it.
  var uiPixelWidth: Int?
  var uiPixelHeight: Int?
  var scale: Double
  var maxFps: Int
  /// nil means the client cannot know (iOS < 11). That is NOT
  /// the same as all-zero insets, which means "measured, nothing in the way".
  var safeArea: SafeArea?

  nonisolated struct SafeArea: Codable, Equatable {
    var top: Double = 0
    var left: Double = 0
    var bottom: Double = 0
    var right: Double = 0

    var isEmpty: Bool { top == 0 && left == 0 && bottom == 0 && right == 0 }
  }

  /// The part of the panel the client can actually draw in, in pixels.
  /// Without a reported safe area this is the whole panel.
  var usablePixels: (width: Int, height: Int) {
    guard let sa = safeArea, !sa.isEmpty else { return (pixelWidth, pixelHeight) }
    let w = (Double(pointWidth) - sa.left - sa.right) * scale
    let h = (Double(pointHeight) - sa.top - sa.bottom) * scale
    guard w > 1, h > 1 else { return (pixelWidth, pixelHeight) }
    return (Int(w.rounded()), Int(h.rounded()))
  }

  /// False when the UI layer sees a different panel than the hardware has,
  /// i.e. the app is being scaled by iOS instead of rendering natively.
  var rendersNatively: Bool {
    guard let uw = uiPixelWidth, let uh = uiPixelHeight else { return true }
    return uw == pixelWidth && uh == pixelHeight
  }
}

/// What the client's OS can decode at all - hardware or software, deliberately
/// not distinguished: a slow software decode is the user's call to make, not a
/// reason to hide the option.
nonisolated struct DeviceCodecs: Codable, Equatable {
  var avc: Bool = true
  var hevc: Bool = false

  init(avc: Bool = true, hevc: Bool = false) {
    self.avc = avc
    self.hevc = hevc
  }

  /// A missing key means "didn't say", not a decode failure: this struct is
  /// parsed straight off the wire, and one unknown field is no reason to throw
  /// away everything the device told us about itself.
  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    avc = try c.decodeIfPresent(Bool.self, forKey: .avc) ?? true
    hevc = try c.decodeIfPresent(Bool.self, forKey: .hevc) ?? false
  }

  /// What this device can decode, in the order "Авто" would pick them (see
  /// `VideoCodec.preferred`). One entry means there is nothing to choose
  /// between, and the settings window drops the codec control.
  var available: [VideoCodec] {
    var l: [VideoCodec] = []
    if avc { l.append(.avc) }
    if hevc { l.append(.hevc) }
    return l
  }
}

// MARK: - Aspect ratio

/// How the streamed shape is decided for a device.
nonisolated enum AspectSource: Equatable {
  /// The user pinned a ratio in the settings window.
  case manual(width: Int, height: Int)
  /// The client measured its safe area and it is what we stream.
  case safeArea
  /// The client couldn't tell us, so the ratio rule below applies.
  case rule

  var label: String {
    switch self {
    case .manual(let w, let h): return String(localized: "Задано вручную: \(w):\(h)")
    case .safeArea: return String(localized: "По безопасной зоне устройства")
    case .rule: return String(localized: "По расчёту — устройство не сообщило безопасную зону")
    }
  }
}

nonisolated enum AspectRatio {
  /// Panels wider than this get their ratio forced. 16:9 is 1.7778 and the
  /// widest 16:9 panel rounds to 1.7787, so the cut sits just above both:
  /// every iPad and every pre-notch iPhone is left alone.
  static let forceAbove = 1.8
  /// What those panels are forced to. The landscape safe area of every notched
  /// iPhone measures between 1.97 and 2.05, so 2:1 sits in the middle of the
  /// range and wastes at most ~2% once the client letterboxes into it.
  static let forced = (w: 2, h: 1)

  /// Ratios offered as one-tap presets. `nil` is "Авто". 2:1 is deliberately
  /// absent: it is the same number as 18:9, and `forced` above already is it.
  static let presets: [(w: Int, h: Int)] = [(16, 9), (18, 9), (4, 3), (3, 2)]

  /// Largest `aspect`-shaped rectangle that fits inside `box`, both dimensions
  /// even (encoders reject odd sizes).
  static func inscribe(_ box: (width: Int, height: Int), aspect: (w: Int, h: Int))
    -> (width: Int, height: Int)
  {
    guard aspect.w > 0, aspect.h > 0, box.width > 0, box.height > 0 else { return even(box) }
    let target = Double(aspect.w) / Double(aspect.h)
    let boxRatio = Double(box.width) / Double(box.height)
    if boxRatio > target {
      // Box is wider than wanted: height binds.
      return even((width: Int((Double(box.height) * target).rounded()), height: box.height))
    }
    return even((width: box.width, height: Int((Double(box.width) / target).rounded())))
  }

  /// The fallback when nothing better is known: leave normal panels alone,
  /// squash the very wide ones to `forced`.
  static func applyRule(_ box: (width: Int, height: Int)) -> (width: Int, height: Int) {
    let long = max(box.width, box.height), short = min(box.width, box.height)
    guard short > 0, Double(long) / Double(short) > forceAbove else {
      return even((width: long, height: short))
    }
    return inscribe((width: long, height: short), aspect: forced)
  }

  static func even(_ s: (width: Int, height: Int)) -> (width: Int, height: Int) {
    (max(2, s.width & ~1), max(2, s.height & ~1))
  }
}
