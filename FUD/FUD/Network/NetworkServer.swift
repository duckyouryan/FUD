import Foundation
import Network

// @MainActor because every call below is already delivered on the main queue,
// and saying so lets the conformer be a plain MainActor type. Previously the
// protocol was non-isolated, so ServerController had to wrap each callback in
// `Task { @MainActor in ... }` - and unstructured tasks have no ordering
// guarantee between them. A HELLO could therefore be processed before the
// clientDidConnect that creates its session, in which case `sessions[id]` was
// still nil and the HELLO was dropped on the floor.
@MainActor
protocol NetworkServerDelegate: AnyObject {
  func serverDidRequestKeyframe(_ server: NetworkServer, client: ConnectedClient)
  func server(_ server: NetworkServer, clientDidConnect client: ConnectedClient)
  func server(_ server: NetworkServer, clientDidDisconnect client: ConnectedClient)
  func server(_ server: NetworkServer, client: ConnectedClient, didReceiveStats stats: ClientStats)
  // v4: the client answers our hello with this.
  func server(
    _ server: NetworkServer, client: ConnectedClient,
    didReceiveAuthStatus status: String, token: String?)
  // v4: the client's device description, right after our hello.
  func server(
    _ server: NetworkServer, client: ConnectedClient, didReceiveDevice info: DeviceInfo)
  // v4: an outgoing connect we initiated failed before ever becoming ready.
  func server(_ server: NetworkServer, clientFailedToConnect client: ConnectedClient)
}

class NetworkServer {
  weak var delegate: NetworkServerDelegate?

  private let tcpPort: NWEndpoint.Port
  let udpPortValue: UInt16
  private let udpPort: NWEndpoint.Port
  private var tcpListener: NWListener?
  private var udpListener: NWListener?
  private let queue = DispatchQueue(label: "network.server", qos: .userInteractive)

  // TCP
  private var tcpClients: [ObjectIdentifier: ConnectedClient] = [:]
  private var tcpBuffers: [ObjectIdentifier: Data] = [:]

  // UDP
  private var udpByDevice: [String: NWConnection] = [:]
  private var frameCounters: [String: UInt32] = [:]
  private var pendingSends: [String: Int] = [:]
  private let maxPendingSends = 120
  // Consecutive UDP send failures per device: when the path under the UDP
  // connection dies (cable unplugged), sends fail with "no network route"
  // forever - drop the dead connection after a burst of failures instead of
  // hammering it; the client's next UDP_HELLO re-establishes the target.
  private var udpSendFailures: [String: Int] = [:]
  private let maxUDPSendFailures = 60

  // Link deviceUUID → multiple clients (one per server IP)
  private var clientsByDevice: [String: [ConnectedClient]] = [:]
  // Track primary client (the one that sent UDP_HELLO and is streaming)
  private var primaryClientByDevice: [String: ConnectedClient] = [:]

  static let maxPayload = 1390

  // Port 0 is the one value NWEndpoint.Port rejects, and it is reachable:
  // tcpPort/udpPort are settable on ServerController. Fall back to the
  // defaults rather than trapping in an initialiser.
  init(tcpPort: UInt16, udpPort: UInt16) {
    self.tcpPort = NWEndpoint.Port(rawValue: tcpPort) ?? 7878
    self.udpPortValue = udpPort == 0 ? 7879 : udpPort
    self.udpPort = NWEndpoint.Port(rawValue: udpPort) ?? 7879
  }

  // MARK: - Lifecycle

  func start() {
    startUDP()
  }

  func stop() {
    queue.async { [weak self] in
      guard let self = self else { return }
      self.stopping = true
      self.tcpClients.values.forEach { $0.tcpConnection.cancel() }
      self.udpByDevice.values.forEach { $0.cancel() }
      self.tcpClients.removeAll()
      self.tcpBuffers.removeAll()
      self.udpByDevice.removeAll()
      self.clientsByDevice.removeAll()
      self.primaryClientByDevice.removeAll()
      self.frameCounters.removeAll()
      self.pendingSends.removeAll()
      self.udpSendFailures.removeAll()
      self.udpListener?.cancel()
      self.udpListener = nil
    }
  }

  // v4: no TCP listener - clients don't dial in any more, we dial out
  // (PROTOCOL.md). stop() bookkeeping only.
  private var stopping = false

  // MARK: - Outgoing TCP (protocol v4: we connect to the client)

  /// Connect out to an announcing client (by Bonjour service endpoint for
  /// mDNS discovery, or by literal IP). The returned ConnectedClient is
  /// already registered; `clientDidConnect` fires once the connection is
  /// actually ready, `clientFailedToConnect` if it never gets there.
  /// `deviceUUID` is known from the announcement, so the link is filed under
  /// it right away (no HELLO arrives in this direction in v4).
  @discardableResult
  func connectToClient(endpoint: NWEndpoint, deviceUUID: String) -> ConnectedClient {
    let conn = NWConnection(to: endpoint, using: .tcp)
    return registerOutgoing(conn, deviceUUID: deviceUUID)
  }

  @discardableResult
  func connectToClient(ip: String, port: UInt16, deviceUUID: String) -> ConnectedClient {
    let params = NWParameters.tcp
    // Force link-local connections to use the USB interface: macOS may route
    // 169.254.x.x through Wi-Fi instead of USB, making the client see our Wi-Fi
    // IP and choose Wi-Fi for UDP. Pinning to the server's link-local address
    // guarantees the connection goes over the cable.
    if ip.hasPrefix("169.254."), let usbAddr = serverLinkLocalIP() {
      params.requiredLocalEndpoint = .hostPort(host: .ipv4(usbAddr), port: 0)
    }
    let conn = NWConnection(
      host: NWEndpoint.Host(ip), port: NWEndpoint.Port(rawValue: port) ?? 7878,
      using: params)
    let client = registerOutgoing(conn, deviceUUID: deviceUUID)
    client.remoteIP = ip
    return client
  }
  
  /// Find the server's link-local IP (169.254.x.x) from active interfaces.
  private func serverLinkLocalIP() -> IPv4Address? {
    let interfaces = NetworkInterfaces.allIPv4()
    return interfaces.first(where: { $0.isLinkLocal }).flatMap { IPv4Address($0.ip) }
  }

  /// Re-file a link under the real device UUID once it identifies itself.
  /// Manual connect-by-IP links start out keyed under a "manual:ip"
  /// placeholder; the client's `device` message carries the true uuid.
  /// The property itself is set synchronously (auth handling reads it on
  /// the main actor right after); the dictionary surgery happens on our
  /// queue, where `clientsByDevice` is always mutated.
  func rekeyDeviceUUID(of client: ConnectedClient, to newUUID: String) {
    guard let old = client.deviceUUID, old != newUUID else { return }
    client.deviceUUID = newUUID
    queue.async { [weak self, weak client] in
      guard let self, let client else { return }
      self.clientsByDevice[old]?.removeAll { $0.id == client.id }
      if self.clientsByDevice[old]?.isEmpty ?? true {
        self.clientsByDevice.removeValue(forKey: old)
      }
      self.clientsByDevice[newUUID, default: []].append(client)
    }
  }

  private func registerOutgoing(_ conn: NWConnection, deviceUUID: String) -> ConnectedClient {
    let cid = ObjectIdentifier(conn)
    let client = ConnectedClient(tcpConnection: conn)
    client.isOutgoing = true
    client.deviceUUID = deviceUUID
    tcpClients[cid] = client
    tcpBuffers[cid] = Data()
    clientsByDevice[deviceUUID, default: []].append(client)

    conn.stateUpdateHandler = { [weak self, weak client] st in
      guard let self = self, let client = client else { return }
      switch st {
      case .ready:
        client.didBecomeReady = true
        client.refreshConnectionType()
        DispatchQueue.main.async {
          MainActor.assumeIsolated { self.delegate?.server(self, clientDidConnect: client) }
        }
      case .failed, .cancelled:
        let wasReady = client.state != .connecting
        self.tcpDrop(client)
        if !wasReady {
          DispatchQueue.main.async {
            MainActor.assumeIsolated {
              self.delegate?.server(self, clientFailedToConnect: client)
            }
          }
        }
      default: break
      }
    }
    conn.start(queue: queue)
    tcpRead(conn, client)
    // NWConnection can sit in .waiting forever (slow mDNS resolve, dead
    // path): neither .ready nor .failed ever arrives, the card says
    // "Подключение…" and only a second tap gets through. Force it to fail
    // so the controller's silent redial gets its turn.
    queue.asyncAfter(deadline: .now() + 6) { [weak self, weak client] in
      guard let self, let client, !client.didBecomeReady else { return }
      Log.warn("[v4] connect to \(client.deviceUUID ?? "?") timed out, cancelling")
      conn.cancel()
    }
    return client
  }

  private func tcpRead(_ conn: NWConnection, _ client: ConnectedClient) {
    conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) {
      [weak self] data, _, complete, err in
      guard let self = self else { return }
      if err != nil || complete {
        self.tcpDrop(client)
        return
      }
      if let data = data, !data.isEmpty {
        let cid = ObjectIdentifier(conn)
        self.tcpBuffers[cid]?.append(data)
        self.processTCPBuf(cid, client)
      }
      self.tcpRead(conn, client)
    }
  }

  private func processTCPBuf(_ cid: ObjectIdentifier, _ client: ConnectedClient) {
    // Split on newline bytes *before* UTF-8 decoding: decoding the whole
    // buffer at once meant any invalid byte (or a multibyte char split
    // right at the final read boundary, never completed) made the decode
    // fail forever - the buffer was never drained again and every further
    // message from this client was silently ignored.
    guard let buf = tcpBuffers[cid], let lastNL = buf.lastIndex(of: 0x0A) else { return }
    let linesData = buf[buf.startIndex...lastNL]
    tcpBuffers[cid] = Data(buf[buf.index(after: lastNL)...])

    for lineData in linesData.split(separator: 0x0A, omittingEmptySubsequences: true) {
      guard let line = String(data: Data(lineData), encoding: .utf8) else { continue }
      let t = line.trimmingCharacters(in: .whitespacesAndNewlines)
      if !t.isEmpty { handleTCPLine(t, client) }
    }
  }

  private func handleTCPLine(_ line: String, _ client: ConnectedClient) {
    let msg = ClientMessage.parseLine(line)
    switch msg {
    case .disconnect:
      tcpDrop(client)
    case .requestKeyframe:
      DispatchQueue.main.async {
        MainActor.assumeIsolated { self.delegate?.serverDidRequestKeyframe(self, client: client) }
      }
    case .ping:
      sendMessage(.pong, to: client)
      Log.trace(
        "[Server] PING from \(client.deviceUUID?.prefix(8) ?? "unknown") on \(client.connectedIP), sent PONG")
    case .unknown:
      break
    case .auth(let status, let token):
      DispatchQueue.main.async {
        MainActor.assumeIsolated {
          self.delegate?.server(
            self, client: client, didReceiveAuthStatus: status, token: token)
        }
      }
    case .device(let info):
      DispatchQueue.main.async {
        MainActor.assumeIsolated {
          self.delegate?.server(self, client: client, didReceiveDevice: info)
        }
      }
    }
  }

  private func tcpDrop(_ client: ConnectedClient) {
    let cid = ObjectIdentifier(client.tcpConnection)
    guard tcpClients.removeValue(forKey: cid) != nil else { return }
    tcpBuffers.removeValue(forKey: cid)

    if let uuid = client.deviceUUID {
      // Remove this specific connection
      clientsByDevice[uuid]?.removeAll(where: { $0.id == client.id })

      // If no more connections for this device, clean up
      if clientsByDevice[uuid]?.isEmpty ?? true {
        clientsByDevice.removeValue(forKey: uuid)
        primaryClientByDevice.removeValue(forKey: uuid)
        udpByDevice.removeValue(forKey: uuid)?.cancel()
        frameCounters.removeValue(forKey: uuid)
        pendingSends.removeValue(forKey: uuid)
        udpSendFailures.removeValue(forKey: uuid)
        Log.info("[Server] Device \(uuid.prefix(8)) fully disconnected")
      } else {
        Log.info(
          "[Server] Device \(uuid.prefix(8)) still has "
            + "\(clientsByDevice[uuid]?.count ?? 0) link(s)")
        // If the dropped client was primary, clear it (will be reassigned on next UDP_HELLO)
        if primaryClientByDevice[uuid]?.id == client.id {
          primaryClientByDevice.removeValue(forKey: uuid)
        }
      }
    }
    client.tcpConnection.cancel()

    DispatchQueue.main.async {
      MainActor.assumeIsolated {
        client.state = .disconnected
        self.delegate?.server(self, clientDidDisconnect: client)
      }
    }
  }

  // MARK: - UDP Listener

  private var udpListenRetries = 0

  private func startUDP() {
    let p = NWParameters.udp
    p.allowLocalEndpointReuse = true
    do { udpListener = try NWListener(using: p, on: udpPort) } catch {
      Log.info("[Server] UDP error: \(error)")
      scheduleUDPRetry()
      return
    }

    udpListener?.newConnectionHandler = { [weak self] c in
      // `self!` here would trap if the server was torn down between the
      // optional-chained hop onto the queue and the body running - the block
      // holds self weakly throughout, so it can go away underneath it.
      guard let self = self else { return }
      self.queue.async { [weak self] in
        guard let self = self else { return }
        c.start(queue: self.queue)
        self.udpRead(c)
      }
    }
    udpListener?.stateUpdateHandler = { [weak self] s in
      switch s {
      case .ready:
        Log.info("[Server] UDP on \(self?.udpPortValue ?? 0)")
        self?.queue.async { self?.udpListenRetries = 0 }
      case .failed(let e):
        Log.info("[Server] UDP failed: \(e)")
        self?.queue.async {
          self?.udpListener?.cancel()
          self?.udpListener = nil
          self?.scheduleUDPRetry()
        }
      default: break
      }
    }
    udpListener?.start(queue: queue)
  }

  private func scheduleUDPRetry() {
    guard !stopping, udpListenRetries < 15 else { return }
    udpListenRetries += 1
    Log.info("[Server] retrying UDP listener in 1s (attempt \(udpListenRetries))")
    queue.asyncAfter(deadline: .now() + 1) { [weak self] in
      guard let self = self, !self.stopping, self.udpListener == nil else { return }
      self.startUDP()
    }
  }

  private func udpRead(_ conn: NWConnection) {
    conn.receiveMessage { [weak self] data, _, _, err in
      guard let self = self else { return }
      if err != nil {
        conn.cancel()
        return
      }
      if let data = data, !data.isEmpty { self.handleUDP(data, conn) }
      self.udpRead(conn)
    }
  }

  private func handleUDP(_ data: Data, _ conn: NWConnection) {
    switch UDPClientMessage.parse(data) {
    case .hello(let uuid):
      // UDP can duplicate packets: a re-delivered UDP_HELLO arrives on the
      // *same* NWConnection - cancelling it here would kill the live stream.
      if let old = udpByDevice[uuid], old !== conn { old.cancel() }
      udpByDevice[uuid] = conn
      udpSendFailures[uuid] = 0

      // Find which client sent this UDP_HELLO (by matching the local IP the
      // packet arrived on against each TCP link's connectedIP) and make it
      // primary. The old code looped over every TCP link for the device and
      // unconditionally overwrote primaryClientByDevice each iteration, so it
      // always ended up as whichever link happened to be last in the array -
      // not necessarily the one the client actually picked to stream over.
      var localIP: String?
      if case .hostPort(let host, _) = conn.currentPath?.localEndpoint, case .ipv4(let addr) = host {
        localIP = "\(addr)"
      }

      if let clients = clientsByDevice[uuid] {
        for client in clients { client.udpConnection = conn }
        let primary = localIP.flatMap { ip in clients.first { $0.connectedIP == ip } } ?? clients.last
        if let primary = primary, primaryClientByDevice[uuid]?.id != primary.id {
          primaryClientByDevice[uuid] = primary
          Log.info("[Server] Device \(uuid.prefix(8)) streaming on IP \(primary.connectedIP)")
        }
      }
    case .stats(let stats):
      deliverStats(stats, from: conn)
    case .unknown: break
    }
  }

  private func deliverStats(_ stats: ClientStats, from conn: NWConnection) {
    let connId = ObjectIdentifier(conn)
    for (uuid, uc) in udpByDevice where ObjectIdentifier(uc) == connId {
      if let client = primaryClientByDevice[uuid] {
        DispatchQueue.main.async {
          MainActor.assumeIsolated {
            client.lastStats = stats
            self.delegate?.server(self, client: client, didReceiveStats: stats)
          }
        }
        //Log.trace("stats \(uuid.prefix(8)): \(stats.fps)fps loss \(String(format: "%.1f", stats.lossRate * 100))% " + "net \(String(format: "%.1f", stats.netMs)) dec \(String(format: "%.1f", stats.decodeMs)) rnd \(String(format: "%.1f", stats.renderMs)) " + "tot \(String(format: "%.1f", stats.totalMs))ms, \(String(format: "%.1f", Double(stats.throughputBps) * 8 / 1e6)) Mbps")
      }
      break
    }
  }

  // MARK: - Send Video (UDP)

  func send(_ data: Data, to client: ConnectedClient) {
    queue.async { [weak self] in
      guard let self = self, let uuid = client.deviceUUID,
        let conn = self.udpByDevice[uuid]
      else { return }

      let pending = self.pendingSends[uuid] ?? 0
      if pending > self.maxPendingSends { return }

      let mp = Self.maxPayload
      let total = max(1, (data.count + mp - 1) / mp)
      let fid = self.frameCounters[uuid] ?? 0
      self.frameCounters[uuid] = fid &+ 1
      self.pendingSends[uuid] = pending + total

      for i in 0..<total {
        let s = i * mp
        let e = min(s + mp, data.count)
        var pkt = Data(count: 8)
        withUnsafeBytes(of: fid.bigEndian) { pkt.replaceSubrange(0..<4, with: $0) }
        withUnsafeBytes(of: UInt16(i).bigEndian) { pkt.replaceSubrange(4..<6, with: $0) }
        withUnsafeBytes(of: UInt16(total).bigEndian) { pkt.replaceSubrange(6..<8, with: $0) }
        pkt.append(data.subdata(in: s..<e))
        conn.send(
          content: pkt,
          completion: .contentProcessed { [weak self] err in
            self?.queue.async {
              guard let self = self else { return }
              self.pendingSends[uuid] = max(0, (self.pendingSends[uuid] ?? 0) - 1)
              if err == nil {
                self.udpSendFailures[uuid] = 0
              } else {
                let n = (self.udpSendFailures[uuid] ?? 0) + 1
                self.udpSendFailures[uuid] = n
                if n >= self.maxUDPSendFailures, self.udpByDevice[uuid] === conn {
                  Log.warn("[Server] UDP path for \(uuid.prefix(8)) is dead, dropping connection")
                  self.udpByDevice.removeValue(forKey: uuid)?.cancel()
                  self.udpSendFailures[uuid] = 0
                }
              }
            }
          })
      }
    }
  }

  // MARK: - Send Control (TCP)

  func sendMessage(_ message: ServerMessage, to client: ConnectedClient) {
    queue.async {
      guard let d = message.line().data(using: .utf8) else { return }
      client.tcpConnection.send(content: d, completion: .contentProcessed { _ in })
    }
  }

  /// The UDP port is the server's to know, so it is filled in here rather than
  /// by every caller that builds a config.
  func sendConfig(_ config: ServerConfig, to client: ConnectedClient) {
    var c = config
    c.udpPort = Int(udpPortValue)
    sendMessage(.config(c), to: client)
  }

  func disconnectClient(_ client: ConnectedClient) {
    sendMessage(.disconnect, to: client)
    queue.asyncAfter(deadline: .now() + 0.1) { [weak self] in self?.tcpDrop(client) }
  }
}
