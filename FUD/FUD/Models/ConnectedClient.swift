import Combine
import CoreGraphics
import Foundation
import Network

class ConnectedClient: Identifiable, ObservableObject {
  let id: UUID
  let tcpConnection: NWConnection
  let connectedAt: Date
  /// Our local IP for this TCP link (which server interface the client
  /// reached us on). var, not let: at init the connection isn't .ready yet
  /// so currentPath is nil - refreshConnectionType() fills both fields in.
  var connectedIP: String

  @Published var state: ClientState = .connecting
  /// The TCP link reached .ready. state alone can't say it: nothing marks a
  /// ready-but-not-yet-authenticated link, and the connect timeout needs to
  /// tell "still dialling" from "up".
  var didBecomeReady = false
  @Published var lastStats: ClientStats?
  @Published var lastError: String?
  @Published var connectionType: String = "Unknown"

  var device: KnownDevice?
  var pipeline: StreamingPipeline?
  var displayID: CGDirectDisplayID?
  /// v4: we connected out to this client (reversed roles), vs the client
  /// dialling in (v3). Drives which hello/auth flow runs on link-up.
  var isOutgoing = false

  // Written on NetworkServer's queue (HELLO/UDP handling) but read from the
  // MainActor (ServerController) - guard with a lock.
  private let syncLock = NSLock()
  private var _deviceUUID: String?
  private var _udpConnection: NWConnection?
  private var _remoteIP: String?

  var deviceUUID: String? {
    get { syncLock.lock(); defer { syncLock.unlock() }; return _deviceUUID }
    set { syncLock.lock(); _deviceUUID = newValue; syncLock.unlock() }
  }
  /// The client's address this link talks to (the far end), as opposed to
  /// `connectedIP`, which is OUR end. Lets the server tell which of a device's
  /// announced addresses already have a link, e.g. to add a USB link later.
  var remoteIP: String? {
    get { syncLock.lock(); defer { syncLock.unlock() }; return _remoteIP }
    set { syncLock.lock(); _remoteIP = newValue; syncLock.unlock() }
  }
  var udpConnection: NWConnection? {
    get { syncLock.lock(); defer { syncLock.unlock() }; return _udpConnection }
    set { syncLock.lock(); _udpConnection = newValue; syncLock.unlock() }
  }

  init(id: UUID = UUID(), tcpConnection: NWConnection) {
    self.id = id
    self.tcpConnection = tcpConnection
    self.connectedAt = Date()
    self.connectedIP = Self.extractLocalIP(from: tcpConnection)
    self.connectionType = Self.detectConnectionType(from: tcpConnection)
  }

  /// Re-read the TCP remote endpoint now that the link is up. At init the
  /// connection isn't .ready yet (currentPath is nil), so connectionType
  /// would stick at "Unknown" forever without this - the card then hides
  /// the links row entirely.
  func refreshConnectionType() {
    connectionType = Self.detectConnectionType(from: tcpConnection)
    let ip = Self.extractLocalIP(from: tcpConnection)
    if ip != "Unknown" { connectedIP = ip }
    if remoteIP == nil,
      case .hostPort(let host, _)? = tcpConnection.currentPath?.remoteEndpoint,
      case .ipv4(let addr) = host
    {
      // IPv4Address may print an interface scope ("169.254.1.2%en7").
      remoteIP = "\(addr)".split(separator: "%").first.map(String.init)
    }
  }

  var name: String { device?.name ?? "Неизвестно" }

  var authAge: TimeInterval {
    guard state == .authenticating else { return 0 }
    return Date().timeIntervalSince(connectedAt)
  }

  /// Which transport the video (UDP) is on, from the UDP socket's remote
  /// endpoint. nil until the UDP link is up.
  var udpConnectionType: String? {
    guard let conn = udpConnection,
      case .hostPort(let host, _) = conn.currentPath?.remoteEndpoint,
      case .ipv4(let addr) = host
    else { return nil }
    return "\(addr)".hasPrefix("169.254.") ? "USB" : "Wi-Fi"
  }

  private static func extractLocalIP(from connection: NWConnection) -> String {
    // Extract local endpoint (server's IP that client connected to)
    switch connection.currentPath?.localEndpoint {
    case .hostPort(let host, _):
      if case .ipv4(let addr) = host {
        return "\(addr)"
      }
    default:
      break
    }
    return "Unknown"
  }

  private static func detectConnectionType(from connection: NWConnection) -> String {
    // Extract local endpoint IP to determine connection type.
    // The local IP tells us which server interface is actually carrying traffic:
    // if the server's local IP is link-local, the connection is on USB;
    // otherwise it's on Wi-Fi. Checking the remote IP (client's address) is
    // unreliable because the OS may route link-local traffic through Wi-Fi
    // instead of USB, making a "169.254.x.x remote" misleading.
    switch connection.currentPath?.localEndpoint {
    case .hostPort(let host, _):
      if case .ipv4(let addr) = host {
        let ip = "\(addr)"
        if ip.hasPrefix("169.254.") {
          return "Link-Local (USB)"
        } else {
          return "Wi-Fi"
        }
      }
    default:
      break
    }
    return "Unknown"
  }
}
