import Foundation
import Network

/// One device announcing itself per PROTOCOL.md v4, discovered over mDNS.
nonisolated struct AnnouncedClient: Identifiable, Equatable {
  let uuid: String
  let name: String
  /// Bonjour service endpoint - connect to this; the OS resolves addresses,
  /// including link-local, which is the whole point of mDNS here.
  let endpoint: NWEndpoint
  let port: UInt16
  /// Screen/codecs description. mDNS TXT carries identity only (NWBrowser
  /// does not hand third parties the TXT record), so this arrives over TCP
  /// after connect, in the `device` message.
  var info: DeviceInfo?
  /// True when the user typed this one's address by hand instead of picking
  /// it from the browser: `uuid` is then a "manual:ip" placeholder until the
  /// client's `device` message tells us the real one, and `name` is the IP.
  var manual = false
  /// The client reported a link-local (USB-cable) interface in its TXT.
  var hasUSB = false
  /// The client's own IPv4 addresses from the TXT `ip` field, link-local
  /// first. Fresher than mDNS A records: the client re-publishes on
  /// interface changes, while iOS's link-local A record flaps. Empty for
  /// clients that predate the field - then resolution fills in.
  var addrs: [String] = []
  /// When we first heard of this device - drives the stable list order.
  /// Preserved across rediscoveries so a flapping mDNS doesn't move the card.
  var firstSeen = Date()

  var id: String { uuid }
}

/// The v4 discovery half on the server, over mDNS (_fud._tcp): clients
/// publish themselves (uuid + device description in the TXT record), and
/// mDNS handles presence, removal and address resolution.
///
/// NWBrowser, not NetServiceBrowser: the latter silently delivers nothing
/// for third-party apps on current macOS without the paid-program multicast
/// entitlement, while NWBrowser only asks for Local Network permission.
final class ClientDiscovery {
  private var browser: NWBrowser?
  private var clients: [String: AnnouncedClient] = [:]
  private let queue = DispatchQueue(label: "discovery.clients")
  private var stopped = false
  private var failedRetries = 0
  /// Periodic TXT rescan: DNSTXTQuery returns cached data from mDNSResponder,
  /// so a client that re-publishes after an interface change (USB cable
  /// re-plugged) stays invisible to the old TXT snapshot. Re-querying every
  /// few seconds picks up the fresh `ip`/`usb` fields without waiting for
  /// NWBrowser to fire.
  private var rescanTimer: DispatchSourceTimer?
  private var lastResults: Set<NWBrowser.Result> = []
  /// Monitor for network interface changes: when a USB cable is plugged in
  /// or unplugged, the server's link-local interface appears or disappears.
  /// NWBrowser doesn't always re-fire when only local interfaces change, so
  /// we force a rescan to pick up fresh TXT records with updated `ip`/`usb`.
  private var pathMonitor: NWPathMonitor?
  private var lastHadLinkLocal = false

  /// Main-queue delivery of the current list.
  var onClientsChanged: (([AnnouncedClient]) -> Void)?

  func start() {
    stopped = false
    let params = NWParameters()
    params.includePeerToPeer = false
    let b = NWBrowser(for: .bonjour(type: "_fud._tcp.", domain: nil), using: params)
    b.browseResultsChangedHandler = { [weak self] results, _ in
      self?.handleResults(results)
    }
    b.stateUpdateHandler = { [weak self] state in
      self?.handleState(state)
    }
    b.start(queue: queue)
    browser = b
    
    // Track link-local interface state: restart browser when USB appears/disappears
    let monitor = NWPathMonitor()
    monitor.pathUpdateHandler = { [weak self] path in
      guard let self else { return }
      self.queue.async { self.checkInterfaceChanges() }
    }
    monitor.start(queue: queue)
    pathMonitor = monitor
    
    let timer = DispatchSource.makeTimerSource(queue: queue)
    timer.schedule(deadline: .now() + 5, repeating: 5)
    timer.setEventHandler { [weak self] in
      self?.rescanClients()
    }
    timer.resume()
    rescanTimer = timer
    
    Log.info("[Discovery] NWBrowser on _fud._tcp")
  }
  
  private func checkInterfaceChanges() {
    let hasLinkLocal = NetworkInterfaces.allIPv4().contains(where: { $0.isLinkLocal })
    let changed = hasLinkLocal != lastHadLinkLocal
    lastHadLinkLocal = hasLinkLocal
    guard changed else { return }
    Log.info("[Discovery] link-local interface \(hasLinkLocal ? "appeared" : "disappeared"), restarting browser for fresh TXT")
    browser?.cancel()
    browser = nil
    lastResults = []
    queue.asyncAfter(deadline: .now() + 1) { [weak self] in
      guard let self, !self.stopped else { return }
      self.start()
    }
  }

  func stop() {
    stopped = true
    rescanTimer?.cancel()
    rescanTimer = nil
    pathMonitor?.cancel()
    pathMonitor = nil
    browser?.cancel()
    browser = nil
  }
  
  private func rescanClients() {
    guard !stopped else { return }
    // Rescan even if lastResults is empty: when a cable is re-plugged, the
    // client disappears from mDNS (lastResults cleared) and NWBrowser needs
    // to re-discover it. Calling handleResults with empty set is safe.
    handleResults(lastResults)
  }

  private func handleState(_ state: NWBrowser.State) {
    switch state {
    case .ready:
      failedRetries = 0
    case .waiting(let e):
      Log.info("[Discovery] browser waiting: \(e)")
    case .failed(let e):
      // A failed browser is final - and without this handler it is also
      // silent, leaving discovery dead until the app restarts. Rebuild it.
      Log.error("[Discovery] browser failed: \(e)")
      browser?.cancel()
      browser = nil
      scheduleRestart()
    default:
      break
    }
  }

  private func scheduleRestart() {
    guard !stopped, failedRetries < 5 else { return }
    failedRetries += 1
    Log.info("[Discovery] restarting browser in 2s (attempt \(failedRetries))")
    queue.asyncAfter(deadline: .now() + 2) { [weak self] in
      guard let self, !self.stopped, self.browser == nil else { return }
      self.start()
    }
  }

  private func handleResults(_ results: Set<NWBrowser.Result>) {
    lastResults = results
    var next: [String: AnnouncedClient] = [:]
    for result in results {
      guard case .service(let name, _, _, _) = result.endpoint else { continue }

      // NWBrowser does not hand the TXT record to third parties on current
      // macOS (metadata=<none>), so uuid/port are queried directly. The name
      // needs DNS escaping for the query (space -> \032).
      let escaped = name.replacingOccurrences(of: " ", with: "\\032")
      var txt = [CChar](repeating: 0, count: 1024)
      guard DNSTXTQuery("\(escaped)._fud._tcp.local.", &txt, txt.count) else {
        Log.info("[Discovery] \(name): no TXT (yet)")
        continue
      }
      let fields = parseTXT(String(cString: txt))
      guard fields["v"] == "4", let uuid = fields["uuid"], !uuid.isEmpty
      else { continue }

      let port = UInt16(fields["port"] ?? "") ?? 7878
      let addrs = (fields["ip"] ?? "").split(separator: ",").map(String.init)
        .filter { IPv4Address($0) != nil }
      next[uuid] = AnnouncedClient(
        uuid: uuid, name: name, endpoint: result.endpoint, port: port, info: nil,
        hasUSB: fields["usb"] == "1", addrs: addrs,
        firstSeen: clients[uuid]?.firstSeen ?? Date())
      Log.info("[Discovery] \(name): uuid \(uuid.prefix(8)) addrs \(addrs.joined(separator: ", "))")
    }

    if next != clients {
      clients = next
      Log.info("[Discovery] clients now: \(next.keys.map { $0.prefix(8) }.joined(separator: ", "))")
      publish()
    }
  }

  private func publish() {
    let list = clients.values.sorted { $0.name < $1.name }
    DispatchQueue.main.async { [weak self] in
      self?.onClientsChanged?(list)
    }
  }

  /// "uuid=...\nv=4\nport=7878" style TXT body into a dictionary.
  private func parseTXT(_ body: String) -> [String: String] {
    var out: [String: String] = [:]
    for entry in body.split(separator: "\n") {
      guard let eq = entry.firstIndex(of: "=") else { continue }
      out[String(entry[..<eq])] = String(entry[entry.index(after: eq)...])
    }
    return out
  }
}

/// Resolve a service instance to every IPv4 it answers on (Wi-Fi + USB
/// link-local). Blocking (~up to 2s): call off the main thread.
/// USB (169.254.x.x) sorts first - the server dials it first and the
/// client's UDP priority then keeps video on the cable while it's alive.
func resolveServiceAddrs(name: String, port: UInt16) -> [String] {
  var out = [CChar](repeating: 0, count: 1024)
  let ok = name.withCString { nPtr in
    "_fud._tcp.".withCString { tPtr in
      "local.".withCString { dPtr in
        DNSAddrsForService(nPtr, tPtr, dPtr, &out, out.count)
      }
    }
  }
  guard ok else { return [] }
  let addrs =
    String(cString: out).split(separator: "\n").map(String.init)
    .filter { !$0.isEmpty }
  // De-dup, USB first, stable order otherwise.
  var seen = Set<String>()
  var uniq: [String] = []
  for a in addrs where seen.insert(a).inserted { uniq.append(a) }
  return uniq.sorted {
    let au = $0.hasPrefix("169.254.")
    let bu = $1.hasPrefix("169.254.")
    if au != bu { return au }
    return $0 < $1
  }
}
