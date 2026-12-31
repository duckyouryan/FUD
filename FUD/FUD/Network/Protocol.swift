import Foundation

// Wire format: one JSON object per line, UTF-8, `t` names the type. Fully
// specified in PROTOCOL.md - keep the two in step.
//
// Version 3 replaced the positional text lines ("HELLO:2:name:model:w:h:...")
// that came before it. Those could only ever grow a field at the end, with
// every reader having to agree on the order, and any ":" in a device name
// shifted the whole message. Unknown keys are ignored here instead, which is
// what makes adding a field a non-event.

nonisolated enum ProtocolVersion {
  // v3: the client connects to us (legacy path, still accepted). v4:
  // we discover and connect out (PROTOCOL.md, top section).
  static let current = 3
  static let reversed = 4
}

// MARK: - Server → Client

nonisolated struct ServerConfig: Codable, Equatable {
  var targetFps: Int
  var bitrate: Int  // AverageBitRate target, bits/sec
  var width: Int
  var height: Int
  var cap: Int = 0  // DataRateLimits ceiling, bits/sec
  var codec: VideoCodec = .avc
  var udpPort: Int = 0
}

nonisolated enum ServerMessage {
  // v4: our hello goes server -> client (reversed roles); token is the one
  // this client issued to us on a previous pairing.
  case helloV4(name: String, token: String?)
  // v4: the PIN is shown on the client's screen and entered in OUR UI.
  case pin(code: String)
  case config(ServerConfig)
  case disconnect
  case pong
  // Announced right before the capture pipeline is torn down and recreated
  // (quality/scale/aspect change): the client suppresses its "stream stalled"
  // detection for the expected gap instead of showing "Reconnecting".
  case streamRestarting

  /// The JSON line to put on the wire, newline included.
  func line() -> String {
    var o: [String: Any]
    switch self {
    case .helloV4(let name, let token):
      o = ["t": "hello", "v": ProtocolVersion.reversed, "name": name]
      if let token, !token.isEmpty { o["token"] = token }
    case .pin(let code):
      o = ["t": "pin", "code": code]
    case .config(let c):
      o = [
        "t": "config", "fps": c.targetFps, "bitrate": c.bitrate, "cap": c.cap,
        "width": c.width, "height": c.height, "udpPort": c.udpPort,
        "codec": c.codec.wireValue,
      ]
    case .disconnect:
      o = ["t": "bye"]
    case .pong:
      o = ["t": "pong"]
    case .streamRestarting:
      o = ["t": "restarting"]
    }
    guard let data = try? JSONSerialization.data(withJSONObject: o),
      let s = String(data: data, encoding: .utf8)
    else { return "{\"t\":\"unknown\"}\n" }
    return s + "\n"
  }
}

// MARK: - Client → Server

nonisolated struct ClientStats {
  let fps: Int
  let lossRate: Double
  // Milliseconds, kept fractional: the wire carries tenths and a frame
  // interval at 60fps is 16.7ms, so rounding to whole milliseconds threw away
  // a tenth of the scale the rate controller compares against.
  let decodeMs: Double
  let totalMs: Double
  var netMs: Double = 0  // reassembly time: first packet -> complete frame
  var renderMs: Double = 0
  var throughputBps: Int = 0
  /// Deepest the client's decoder queue got during the second, and how much of
  /// that second it had work. These are what say whether the device is keeping
  /// up: `fps` only reflects how many frames were sent to it, and `decodeMs`
  /// is the depth of its pipeline rather than its capacity.
  var decoderBacklog: Int = 0
  var decoderBusyPercent: Int = 0
}

nonisolated enum ClientMessage {
  // Client lost a frame and its decoder has no reference left - it shows grey
  // until the next keyframe. Asking costs one small packet and cuts that to a
  // round trip.
  case requestKeyframe
  case disconnect
  case ping
  // v4: the client answers OUR hello with this (statuses: pin/ok/fail).
  case auth(status: String, token: String?)
  // v4: the device description, sent by the client right after our hello
  // (mDNS TXT carries identity only - see PROTOCOL.md).
  case device(info: DeviceInfo)
  case unknown

  static func parseLine(_ str: String) -> ClientMessage {
    guard let data = str.data(using: .utf8),
      let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
      let type = o["t"] as? String
    else {
      Log.debug("[Protocol] unparseable line: \(str.prefix(120))")
      return .unknown
    }

    switch type {
    case "bye": return .disconnect
    case "ping": return .ping
    case "keyframe": return .requestKeyframe
    case "auth":
      guard let status = o["status"] as? String else { return .unknown }
      return .auth(status: status, token: o["token"] as? String)
    case "device":
      guard let deviceObj = o["device"],
        let deviceData = try? JSONSerialization.data(withJSONObject: deviceObj),
        let info = try? JSONDecoder().decode(DeviceInfo.self, from: deviceData)
      else { return .unknown }
      return .device(info: info)
    default: return .unknown
    }
  }
}

// MARK: - Client → Server (UDP binary)
//
// Stays binary on purpose: the stats packet goes out once a second per device
// and the video path is tens of thousands of packets a second.

nonisolated enum UDPClientMessage {
  case hello(deviceUUID: String)
  case stats(ClientStats)
  case unknown

  static func parse(_ data: Data) -> UDPClientMessage {
    if let s = String(data: data, encoding: .utf8), s.hasPrefix("UDP_HELLO:") {
      return .hello(deviceUUID: String(s.dropFirst(10)))
    }
    // Copy into a plain byte array before indexing. `Data` is a sliceable
    // collection whose startIndex is NOT necessarily 0, so `data[0]` traps on
    // any slice that doesn't start at the origin. These packets are 16 bytes,
    // so the copy costs nothing and removes the whole failure mode.
    let b = [UInt8](data)

    guard b.count >= 18, b[0] == 0x04 else { return .unknown }
    func u16(_ i: Int) -> Double { Double(UInt16(b[i]) << 8 | UInt16(b[i + 1])) }
    let throughput = Int(b[12]) << 24 | Int(b[13]) << 16 | Int(b[14]) << 8 | Int(b[15])
    return .stats(
      ClientStats(
        fps: Int(b[1]),
        lossRate: u16(2) / 10000.0,
        decodeMs: u16(6) / 10.0,
        totalMs: u16(10) / 10.0,
        netMs: u16(4) / 10.0,
        renderMs: u16(8) / 10.0,
        throughputBps: throughput,
        decoderBacklog: Int(b[16]),
        decoderBusyPercent: Int(b[17])))
  }
}
