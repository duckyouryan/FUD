import Combine
import Network
import CoreGraphics
import Foundation

@MainActor
class ServerController: ObservableObject {
  static let shared = ServerController()

  @Published var isRunning = false
  @Published var tcpPort: UInt16 = 7878
  @Published var udpPort: UInt16 = 7879

  // Which backend creates the virtual screens. Persisted, because a device
  // reconnecting after a restart has to land on the same kind of screen it
  // had before. Never assign directly from the UI - see switchDisplayProvider,
  // which also moves the screens that already exist.
  @Published private(set) var displayProvider: DisplayProvider = ServerController.loadProvider() {
    didSet {
      UserDefaults.standard.set(displayProvider.rawValue, forKey: DisplayProvider.storageKey)
    }
  }

  var displays: any VirtualDisplayProviding {
    switch displayProvider {
    case .cgVirtual: return CGVirtualDisplayService.shared
    case .betterDisplay: return BetterDisplayService.shared
    }
  }

  /// Stored choice, falling back to whichever backend can actually run when
  /// there is none (first launch, or BetterDisplay never installed).
  private static func loadProvider() -> DisplayProvider {
    if let raw = UserDefaults.standard.string(forKey: DisplayProvider.storageKey),
      let p = DisplayProvider(rawValue: raw)
    {
      return p
    }
    return BetterDisplayService.shared.isAvailable ? .betterDisplay : .cgVirtual
  }

  @Published var connectedClients: [ConnectedClient] = []
  @Published var sessions: [UUID: ClientSession] = [:]
  @Published var lastError: String?

  // v4: devices announcing themselves on the LAN (AirPlay-shaped flow).
  @Published var availableClients: [AnnouncedClient] = []
  // v4 pairing is entered on OUR side: the PIN is on the client's screen.
  @Published var showPINEntry = false
  @Published var pinEntryDeviceName = ""
  // Which announced device the PIN prompt belongs to, so the prompt can sit
  // inside that device's own card.
  @Published var pinEntryDeviceUUID: String?
  private var pendingV4Client: ConnectedClient?
  /// Announcements of devices we are mid-connect with, by uuid. Published:
  /// the UI reads it to show "Подключение…" instead of a live button from
  /// the first tap on (previously nothing visibly changed for 2-4s while
  /// DNS resolution blocked, inviting the double-tap that double-dialled).
  @Published private(set) var pendingAnnounced: [String: AnnouncedClient] = [:]
  /// Outgoing dials that already used their one silent redial. Keyed by
  /// device uuid; cleared on a successful link-up and on final failure.
  private var retriedConnects: Set<String> = []

  /// Devices that authenticated during this app run and may be redialled
  /// automatically when their announcement reappears (client device locked
  /// and came back, Wi-Fi flap). A deliberate user disconnect or device
  /// removal takes the uuid off the list; only a successful auth puts it on.
  private var autoReconnect: Set<String> = []

  /// Called on every discovery list change: a reappearing announcement of a
  /// device that was connected and got dropped is a reconnect request that
  /// should not need a button. No loop risk: a device that stays announced
  /// never re-triggers this, and a failed attempt reports an error and stops
  /// until the announcement actually flaps again.
  private func maybeAutoReconnect(_ list: [AnnouncedClient]) {
    for c in list {
      guard autoReconnect.contains(c.uuid) else { continue }
      guard pendingAnnounced[c.uuid] == nil else { continue }
      if connectedClients.contains(where: { $0.deviceUUID == c.uuid }) { continue }
      Log.info("[v4] auto-redialling \(c.name) (announcement reappeared)")
      connect(toAnnounced: c)
    }
  }

  // MARK: - Late links (USB cable plugged in while already connected)
  //
  // `connect(toAnnounced:)` dials every announced address once, at connect
  // time, and then refuses to run again while the device has a live link - so a
  // cable plugged in during a Wi-Fi stream never got a link of its own, even
  // though discovery saw its 169.254.x.x address. Nothing event-driven can
  // replace a periodic look here: the announcement (client re-publishes within
  // ~10 s) and the Mac's own link-local interface (a few seconds after the
  // cable) come up in either order, and a dial made before both exist fails.

  private var linkWatcher: Task<Void, Never>?
  /// "uuid|ip" -> when we last dialled it. Covers the in-flight window (the
  /// link is only in `connectedClients` once ready; the dial times out at 6 s)
  /// and keeps an unreachable address from being dialled every tick.
  private var extraDials: [String: Date] = [:]
  private let extraDialCooldown: TimeInterval = 8

  private func startLinkWatcher() {
    linkWatcher?.cancel()
    linkWatcher = Task { [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(nanoseconds: 2_000_000_000)
        self?.addMissingLinks()
      }
    }
  }

  /// For every device that is up (authenticated or streaming) dial the
  /// link-local addresses it announces that have no live link yet. The new
  /// link authenticates like any sibling (`handleV4Auth`, `siblingUp`): it gets
  /// its own CONFIG and the client moves its UDP target to it.
  private func addMissingLinks() {
    guard let server, !connectedClients.isEmpty else { return }
    // No cable on our side (yet): nothing to dial.
    guard NetworkInterfaces.allIPv4().contains(where: { $0.isLinkLocal }) else { return }
    let now = Date()
    extraDials = extraDials.filter { now.timeIntervalSince($0.value) < 60 }

    for a in availableClients {
      // Mid-connect: the initial multi-path dial owns the addresses.
      guard pendingAnnounced[a.uuid] == nil else { continue }
      let links = connectedClients.filter { $0.deviceUUID == a.uuid }
      guard links.contains(where: { $0.state == .authenticated || $0.state == .streaming })
      else { continue }
      let have = Set(
        links.compactMap { l -> String? in
          switch l.tcpConnection.state {
          case .cancelled, .failed: return nil
          default: return l.remoteIP
          }
        })
      for ip in a.addrs where ip.hasPrefix("169.254.") && !have.contains(ip) {
        let key = a.uuid + "|" + ip
        if let t = extraDials[key], now.timeIntervalSince(t) < extraDialCooldown { continue }
        extraDials[key] = now
        Log.info("[v4] \(a.name): adding link on \(ip)")
        server.connectToClient(ip: ip, port: a.port, deviceUUID: a.uuid)
      }
    }
  }

  private var server: NetworkServer?
  private var clientDiscovery: ClientDiscovery?

  let deviceManager = DeviceManager.shared

  var port: UInt16 { tcpPort }

  private init() {
    Log.info("[Server] FUD starting")
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.start() }
  }

  func start() {
    guard !isRunning else { return }
    let srv = NetworkServer(tcpPort: tcpPort, udpPort: udpPort)
    srv.delegate = self
    srv.start()
    server = srv

    let clientsDisc = ClientDiscovery()
    clientsDisc.onClientsChanged = { [weak self] list in
      Task { @MainActor [weak self] in
        guard let self else { return }
        self.availableClients = list
        self.maybeAutoReconnect(list)
      }
    }
    clientsDisc.start()
    clientDiscovery = clientsDisc

    startLinkWatcher()
    isRunning = true
  }

  func stop() {
    sessions.values.forEach { $0.stopStreaming() }
    disconnectAllDisplays(sync: false)
    sessions.removeAll()
    connectedClients.removeAll()
    server?.stop()
    server = nil
    clientDiscovery?.stop()
    clientDiscovery = nil
    linkWatcher?.cancel()
    linkWatcher = nil
    for c in coordinators.values { c.submit(.cancelGrace) }
    coordinators.removeAll()
    isRunning = false
  }

  func startStreaming(for c: ConnectedClient, displayID: CGDirectDisplayID) {
    sessions[c.id]?.startStreaming(displayID: displayID)
    objectWillChange.send()
  }

  func stopStreaming(for c: ConnectedClient) {
    guard let s = sessions[c.id] else { return }
    if let d = s.device, let uuid = c.deviceUUID {
      // Manual stop: the user explicitly wants the stream off, not a link
      // dying - always deliberate (display goes off now, no grace period)
      // and never hands off to a sibling link even if one exists, since
      // silently continuing to stream through it isn't what "Остановить"
      // means. Without going through the coordinator here, its state kept
      // believing this link still owned a running pipeline after a manual
      // stop, and the virtual display was never told to turn off.
      coordinator(for: uuid).submit(.depart(
        link: c.id, survivor: nil, isLastLink: true, deliberate: true, graceSeconds: 0,
        stopPipeline: stopClosure(session: s), startPipeline: { false },
        turnDisplayOff: turnDisplayOffClosure(for: d)))
    } else {
      s.stopStreaming()
    }
    objectWillChange.send()
  }

  func disconnectClient(_ c: ConnectedClient) {
    let s = sessions[c.id]
    sessions.removeValue(forKey: c.id)
    connectedClients.removeAll { $0.id == c.id }
    // Deliberate teardown: no silent redial, nothing left pending, and no
    // auto-reconnect when the announcement next flaps - the user said no.
    if let uuid = c.deviceUUID {
      pendingAnnounced.removeValue(forKey: uuid)
      retriedConnects.remove(uuid)
      autoReconnect.remove(uuid)
    }
    server?.disconnectClient(c)
    // Deliberate: the user pressed disconnect, the PIN was refused or auth
    // timed out. Nothing is coming back, so the screen goes off now.
    teardownSessionForDisconnect(c, session: s, deliberate: true)
    disconnectDisplaysIfNoDevices()
    objectWillChange.send()
  }

  // Shared by the manual "disconnect this client" UI action and the network
  // disconnect callback. Same device can have multiple sessions alive at
  // once (USB + Wi-Fi): only tear down the virtual display if this was the
  // last link for the device, and if the disconnecting link owned the
  // pipeline but a sibling link is still up, hand streaming off to it
  // instead (properly serialized against the old capture's async teardown -
  // see DeviceCoordinator.handoff).
  //
  // Callers must remove `client` from `sessions`/`connectedClients` first,
  // since this reads `sessions` to find surviving sibling links.
  private func teardownSessionForDisconnect(
    _ client: ConnectedClient, session s: ClientSession?, deliberate: Bool
  ) {
    // Session already gone (e.g. removed by cleanupStale before this
    // callback fired) - still release pipeline ownership, or the device can
    // never start a pipeline again (claim keeps failing).
    guard let d = s?.device, let uuid = client.deviceUUID else {
      if let uuid = client.deviceUUID {
        coordinator(for: uuid).submit(.depart(
          link: client.id, survivor: nil, isLastLink: false, deliberate: deliberate,
          graceSeconds: displayDisconnectGrace,
          stopPipeline: stopClosure(session: s), startPipeline: { false },
          turnDisplayOff: {}))
      } else {
        s?.stopStreaming()
      }
      return
    }

    let siblings = sessions.values.filter { $0.client.deviceUUID == uuid }
    let survivor = siblings.first
    let cachedDisplayID = s?.displayID

    if siblings.isEmpty {
      NotificationService.shared.notifyClientDisconnected(name: d.name)
    }

    coordinator(for: uuid).submit(.depart(
      link: client.id, survivor: survivor?.client.id, isLastLink: siblings.isEmpty,
      deliberate: deliberate, graceSeconds: displayDisconnectGrace,
      stopPipeline: stopClosure(session: s),
      startPipeline: startClosure(session: survivor, device: d, cachedDisplayID: cachedDisplayID),
      turnDisplayOff: turnDisplayOffClosure(for: d)))
  }

  // MARK: - DeviceCoordinator event closures
  //
  // Small factories instead of inlining at every call site, since the same
  // three shapes (claim-start, handoff-start, stop) recur across
  // approve/reconnect/disconnect/cleanup.

  private func startClosure(
    session: ClientSession?, device: KnownDevice
  ) -> @MainActor @Sendable () async -> Bool {
    { [weak session] in
      guard let session else { return false }
      return await session.beginPipeline(device: device)
    }
  }

  /// Handoff variant: reuse the departing link's already-known displayID
  /// when there is one, instead of asking BetterDisplay again - avoids an
  /// avoidable HTTP round trip and keeps the same CGDirectDisplayID.
  private func startClosure(
    session: ClientSession?, device: KnownDevice, cachedDisplayID: CGDirectDisplayID?
  ) -> @MainActor @Sendable () async -> Bool {
    { [weak session] in
      guard let session else { return false }
      if let did = cachedDisplayID {
        session.startStreaming(displayID: did)
        return true
      }
      return await session.beginPipeline(device: device)
    }
  }

  // `stopStreaming` still takes a completion handler (it's gated on
  // ScreenCaptureKit's async stop, unrelated to BetterDisplayService), so
  // this one still bridges via a checked continuation.
  private func stopClosure(session: ClientSession?) -> @MainActor @Sendable () async -> Void {
    { [weak session] in
      await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
        guard let session else {
          cont.resume()
          return
        }
        session.stopStreaming { cont.resume() }
      }
    }
  }

  /// `provider` is captured now rather than read when the closure runs: during
  /// a backend switch the screen has to be taken down on the backend that owns
  /// it at submission time, not on whatever is current by the time the
  /// coordinator gets round to the event.
  private func turnDisplayOffClosure(
    for device: KnownDevice, using provider: (any VirtualDisplayProviding)? = nil
  ) -> @MainActor @Sendable () async -> Void {
    let target = provider ?? displays
    return {
      Log.info("[Display] \(device.betterDisplayName) off")
      await target.setConnected(name: device.betterDisplayName, on: false)
    }
  }

  /// Move every screen to a different backend: stop the pipelines, tear the
  /// screens down on the provider that has them, then bring them back on the
  /// new one.
  ///
  /// Both halves go through each device's `DeviceCoordinator`, whose event
  /// queue is what guarantees the depart is fully processed before the claim -
  /// starting a capture against a screen the old provider is still tearing
  /// down is exactly the race the coordinator exists to prevent.
  func switchDisplayProvider(to next: DisplayProvider) {
    guard next != displayProvider else { return }
    let previous = displays
    Log.info("[Display] provider \(displayProvider.label) -> \(next.label)")

    // Live links per device, captured before the switch.
    var linksByDevice: [String: [ClientSession]] = [:]
    for s in sessions.values {
      guard s.device != nil, let uuid = s.client.deviceUUID else { continue }
      linksByDevice[uuid, default: []].append(s)
    }

    displayProvider = next  // every `displays` read from here on is the new one
    let activated = displays
    Task { await activated.refreshAvailability() }

    let noTeardown: @MainActor @Sendable () async -> Void = {}
    for (uuid, links) in linksByDevice {
      guard let device = links.first?.device else { continue }
      let coord = coordinator(for: uuid)
      // Every link departs, so whichever one owns the pipeline actually stops
      // it; only the last carries the screen teardown on the old provider.
      for (i, s) in links.enumerated() {
        let isLast = i == links.count - 1
        coord.submit(
          .depart(
            link: s.client.id, survivor: nil, isLastLink: isLast, deliberate: true,
            graceSeconds: 0, stopPipeline: stopClosure(session: s), startPipeline: { false },
            turnDisplayOff: isLast
              ? turnDisplayOffClosure(for: device, using: previous) : noTeardown))
      }
      // Then the first link claims it back, which creates the screen on the
      // new provider (ClientSession.beginPipeline resolves `displays` fresh).
      if let first = links.first {
        coord.submit(
          .claim(link: first.client.id, start: startClosure(session: first, device: device)))
      }
    }

    // Known devices with no live link: nothing to restart, but their screen
    // must not be left standing on a backend we no longer use.
    let live = Set(linksByDevice.values.compactMap { $0.first?.device?.betterDisplayName })
    let idle = deviceManager.knownDevices.map { $0.betterDisplayName }.filter { !live.contains($0) }
    Task { for n in idle { await previous.setConnected(name: n, on: false) } }

    objectWillChange.send()
  }

  // Disconnecting the virtual display used to happen the instant the last link
  // dropped. But a client reconnects within a couple seconds, and tearing the
  // display down and bringing it back gives it a *new* CGDirectDisplayID and
  // makes macOS re-lay-out the desktops: windows scatter, and when two
  // devices come back within milliseconds of each other the arrangement can
  // land on the wrong one - which is what "the iPad got the iPhone's screen"
  // was. Keeping the display alive across a short blip avoids the whole
  // cycle; a reconnect simply cancels the pending disconnect (see
  // DeviceCoordinator.Event.cancelGrace).
  private let displayDisconnectGrace: TimeInterval = 5

  /// Backstop: no connected devices means no virtual screens, whichever path
  /// got us here. Cheap enough to run on every disconnect, and it also mops up
  /// screens left behind by a previous run that crashed.
  private func disconnectDisplaysIfNoDevices() {
    guard connectedClients.isEmpty else { return }
    for c in coordinators.values { c.submit(.cancelGrace) }
    disconnectAllDisplays(sync: false)
  }

  /// Called when a device authenticates again: keep its display exactly as it
  /// is, IDs and window layout included.
  func deviceDidReturn(_ deviceID: String) {
    coordinator(for: deviceID).submit(.cancelGrace)
  }

  // Which client "owns" the capture/encode pipeline for a given device -
  // see DeviceCoordinator. `ClientSession.pipeline` only becomes non-nil
  // *after* an async display round-trip started from `beginPipeline`, so
  // checking `pipeline != nil` here raced when two links for the same
  // device both saw "no pipeline yet" - claiming ownership through the
  // device's actor closes that race.
  private var coordinators: [String: DeviceCoordinator] = [:]

  private func coordinator(for deviceUUID: String) -> DeviceCoordinator {
    if let existing = coordinators[deviceUUID] { return existing }
    let c = DeviceCoordinator()
    coordinators[deviceUUID] = c
    return c
  }

  func removeDevice(_ device: KnownDevice) {
    // Discard rather than just disconnect: the device is gone from the list,
    // so leaving its virtual screen behind in BetterDisplay orphans it - it
    // would never be cleaned up again, since every sweep works off the known
    // device list.
    coordinators.removeValue(forKey: device.id)?.submit(.cancelGrace)
    autoReconnect.remove(device.id)
    Log.info("[Display] discarding \(device.betterDisplayName) - device removed")
    let provider = displays
    Task { await provider.deleteDisplay(for: device) }
    deviceManager.remove(device)
    objectWillChange.send()
  }

  // Detach every virtual display this app manages in BetterDisplay (all
  // known devices, not only live sessions - covers screens left connected
  // by a previous run). `sync` is used at app termination, where an async
  // hop would be killed before the HTTP calls go out.
  func disconnectAllDisplays(sync: Bool) {
    let names = deviceManager.knownDevices.map { $0.betterDisplayName }
    guard !names.isEmpty else { return }
    let provider = displays
    guard sync else {
      Task { for n in names { await provider.setConnected(name: n, on: false) } }
      return
    }
    // App is terminating - an unstructured Task would be killed before its
    // HTTP calls go out, so this one path blocks the calling thread until
    // they actually complete. Only defensible here: the process is about to
    // exit anyway, so there's no UI left to freeze.
    let sema = DispatchSemaphore(value: 0)
    Task {
      for n in names { await provider.setConnected(name: n, on: false) }
      sema.signal()
    }
    _ = sema.wait(timeout: .now() + 3)
  }

  func availableDisplays() -> [DisplayInfo] { DisplayInfo.allDisplays() }

  // VideoToolbox is the only backend; the selector a second one would need
  // is gone from the UI.
  func resolveBackend(isUSB: Bool) -> EncoderBackend { .videotoolbox }

  /// Name from the announcement (or the manual IP), for a card whose
  /// `device` message has not arrived yet - without this the card reads
  /// "Неизвестно" for the whole connect/PIN phase.
  func announcedName(for uuid: String?) -> String? {
    guard let uuid else { return nil }
    return pendingAnnounced[uuid]?.name
      ?? availableClients.first(where: { $0.uuid == uuid })?.name
  }

  // MARK: - v4: connect out to an announcing client

  func connect(toAnnounced c: AnnouncedClient) {
    guard server != nil else { return }
    // A connect is already in flight: the card reads "Подключение…" from
    // pendingAnnounced, and a second tap must not start a parallel batch of
    // dials (both would register as sibling links and double everything).
    guard pendingAnnounced[c.uuid] == nil else { return }
    // A live link for this device means a second tap should do nothing. A
    // DEAD one (link died without a disconnect callback, e.g. app slept)
    // must not block reconnecting forever - that was the "Подключить does
    // nothing until restart" case.
    connectedClients.removeAll {
      guard $0.deviceUUID == c.uuid else { return false }
      switch $0.tcpConnection.state {
      case .cancelled, .failed: return true
      default: return false
      }
    }
    if connectedClients.contains(where: { $0.deviceUUID == c.uuid }) { return }
    Log.info("[v4] connecting to \(c.name) at \(c.endpoint)")
    pendingAnnounced[c.uuid] = c
    scheduleConnectCheck(uuid: c.uuid)
    // Multi-path dial: one TCP link per address, USB first. The client's own
    // address list from the announcement TXT is authoritative and fresh (it
    // re-publishes on interface changes, while the link-local mDNS A record
    // flaps on iOS) - DNS resolution only tops it up. Resolution blocks, so
    // background; TXT addrs alone would let this start instantly.
    let announced = c
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      let resolved = resolveServiceAddrs(name: announced.name, port: announced.port)
      Task { @MainActor [weak self] in
        guard let self, let server = self.server else { return }
        // User bailed meanwhile (or a redial already re-queued us).
        guard self.pendingAnnounced[announced.uuid] != nil else { return }
        var addrs = announced.addrs
        for a in resolved where !addrs.contains(a) { addrs.append(a) }
        if addrs.isEmpty {
          Log.info("[v4] no addrs resolved for \(announced.name), endpoint fallback")
          server.connectToClient(endpoint: announced.endpoint, deviceUUID: announced.uuid)
          return
        }
        Log.info("[v4] dialling \(announced.name) on \(addrs.joined(separator: ", "))")
        for ip in addrs {
          server.connectToClient(ip: ip, port: announced.port, deviceUUID: announced.uuid)
        }
      }
    }
  }

  /// Placeholder key prefix for manual connect-by-IP links: the real uuid
  /// only arrives later, inside the client's `device` message.
  static let manualPrefix = "manual:"

  /// Manual fallback for when mDNS does not reach the device (multicast
  /// filtered, different subnet). Identity and the stored pairing token are
  /// unknown until the `device` message arrives, so the first manual connect
  /// is always a pairing; later ones find the token under the real uuid.
  func connect(toIP rawIP: String) {
    guard let server else { return }
    let ip = rawIP.trimmingCharacters(in: .whitespaces)
    guard let addr = IPv4Address(ip) else {
      lastError = String(localized: "Некорректный IP: \(ip)")
      return
    }
    let tempID = Self.manualPrefix + ip
    if connectedClients.contains(where: { $0.deviceUUID == tempID }) { return }
    if pendingAnnounced[tempID] != nil { return }
    Log.info("[v4] manual connect to \(ip)")
    pendingAnnounced[tempID] = AnnouncedClient(
      uuid: tempID, name: ip,
      endpoint: .hostPort(host: .ipv4(addr), port: 7878),
      port: 7878, info: nil, manual: true)
    server.connectToClient(ip: ip, port: 7878, deviceUUID: tempID)
    scheduleConnectCheck(uuid: tempID)
  }

  /// One connect attempt dials N paths at once (USB + Wi-Fi), so individual
  /// path failures are NORMAL (cable unplugged = USB dial fails, Wi-Fi wins)
  /// and must not error or redial by themselves. Instead each attempt gets
  /// one delayed verdict: 8s after dialling (past the 6s connect timeout),
  /// if no link for the device ever became ready, spend the one silent
  /// redial - and only when that round also yields nothing, show an error.
  private var pendingConnectChecks: Set<String> = []

  private func scheduleConnectCheck(uuid: String) {
    guard !pendingConnectChecks.contains(uuid) else { return }
    pendingConnectChecks.insert(uuid)
    Task { @MainActor [weak self] in
      try? await Task.sleep(nanoseconds: 8_000_000_000)
      guard let self else { return }
      self.pendingConnectChecks.remove(uuid)
      // Resolved already (auth ok clears pendingAnnounced) or bailed.
      guard self.pendingAnnounced[uuid] != nil else { return }
      let links = self.connectedClients.filter { $0.deviceUUID == uuid }
      // A link past "connecting" is fine: authenticated streams, and
      // authenticating means the PIN prompt is up and user-paced. Only a
      // link still in .connecting 8s after the dial never even answered our
      // hello - the client side wedged before auth (e.g. its listener
      // survived iOS suspension in a half-dead state). Such a zombie used to
      // park the card on "Подключение…" forever: it sits in
      // connectedClients, so both the redial and every later tap no-opped.
      if links.contains(where: { $0.state != .connecting }) { return }
      // retryDial BEFORE dropping the zombies: it owns the one-shot budget,
      // and the drops' disconnect callbacks must lose that race, not win it.
      let redialling = self.retryDial(uuid: uuid)
      for l in links { self.dropUnansweredLink(l) }
      if redialling {
        // Redial queued: it re-enters connect(), which schedules a fresh
        // check for the second round via the same path. If connect() bails
        // early (user tapped twice), no fresh check exists - schedule one.
        if self.pendingAnnounced[uuid] != nil,
          !self.pendingConnectChecks.contains(uuid)
        {
          self.scheduleConnectCheck(uuid: uuid)
        }
        return
      }
      self.pendingAnnounced.removeValue(forKey: uuid)
      self.retriedConnects.remove(uuid)
      self.lastError = String(localized: "Не удалось подключиться к \(self.announcedName(for: uuid) ?? uuid)")
    }
  }

  /// A ready link that never answered our hello: cancel it and let the
  /// network-layer disconnect callback do the session/coordinator teardown
  /// (our local removal lands first - we are on the main actor, the callback
  /// hops onto it afterwards).
  private func dropUnansweredLink(_ c: ConnectedClient) {
    Log.warn("[v4] dropping unanswered link to \(c.deviceUUID ?? "?")")
    sessions.removeValue(forKey: c.id)
    connectedClients.removeAll { $0.id == c.id }
    server?.disconnectClient(c)
  }

  /// One silent redial for an outgoing link that died before pairing
  /// completed: failure to establish, or the client rejecting the dial while
  /// winding down its previous session. The user sees an error only when the
  /// redial fails too. Returns true when a redial was scheduled.
  private func retryDial(uuid: String) -> Bool {
    guard let announced = pendingAnnounced[uuid], !retriedConnects.contains(uuid)
    else { return false }
    retriedConnects.insert(uuid)
    Log.info("[v4] redialling \(announced.name) once")
    Task { @MainActor [weak self] in
      try? await Task.sleep(nanoseconds: 1_500_000_000)
      // The user may have abandoned the card meanwhile.
      guard let self, self.pendingAnnounced[uuid] != nil else { return }
      // connect() refuses to run while a pending entry exists (that's the
      // double-tap guard) - hand the attempt over cleanly.
      self.pendingAnnounced.removeValue(forKey: uuid)
      self.connect(toAnnounced: announced)
    }
    return true
  }

  /// v4 auth answer from the client. `pin`: the code is on its screen, so
  /// OUR UI asks for it. `ok`: store the issued token and start streaming.
  /// Multi-path: EVERY link authenticates and gets its own CONFIG (the
  /// client waits for configs from all its links before picking the UDP
  /// target). Only the first link claims the pipeline + notifies; sibling
  /// links join silently - the coordinator drops their claim and the depart
  /// handoff makes them survivors if the owner dies.
  private func handleV4Auth(_ status: String, token: String?, client: ConnectedClient) {
    guard let uuid = client.deviceUUID else { return }
    Log.info("[v4] auth status from \(uuid.prefix(8)): \(status)")
    switch status {
    case "ok":
      autoReconnect.insert(uuid)
      guard let session = sessions[client.id] else { return }
      let info =
        pendingAnnounced[uuid]?.info ?? client.device?.info
        ?? deviceManager.device(byId: uuid)?.info
      guard let info else { return }
      // The description is refreshed from every announcement, like it was
      // from every hello; the card should never have to fall back to "Unknown".
      let existing = deviceManager.device(byId: uuid)
      let device = KnownDevice(
        id: uuid, authToken: token ?? existing?.authToken ?? KnownDevice.generateToken(),
        customName: existing?.customName,
        reportedName: client.device?.reportedName ?? existing?.reportedName,
        info: info,
        settings: existing?.settings ?? DeviceStreamSettings(), lastConnected: Date())
      pendingAnnounced.removeValue(forKey: uuid)
      showPINEntry = false
      pinEntryDeviceUUID = nil
      if pendingV4Client?.id == client.id { pendingV4Client = nil }
      let siblingUp = sessions.values.contains {
        $0.client.deviceUUID == uuid && $0.client.id != client.id
          && ($0.client.state == .authenticated || $0.client.state == .streaming)
      }
      if siblingUp {
        // Second path: join without fanfare - device row, token persist,
        // CONFIG for the client's per-link collection. No claim (owned),
        // no notification (already shown).
        session.device = device
        client.device = device
        client.state = .authenticated
        DeviceManager.shared.addOrUpdate(device)
        if let server { server.sendConfig(configFor(device: device), to: client) }
        objectWillChange.send()
        return
      }
      session.authenticateV4(device: device)
      coordinator(for: uuid).submit(
        .claim(link: client.id, start: startClosure(session: session, device: device)))
      objectWillChange.send()
    case "pin":
      // The client just rejected whatever token we presented: our stored
      // credential for it is wrong (device wiped/repaired elsewhere). Drop
      // it, so the next connect is a clean pairing and not a retry loop.
      if var d = deviceManager.device(byId: uuid), !d.authToken.isEmpty {
        d.authToken = ""
        deviceManager.addOrUpdate(d)
        Log.info("[v4] stored token for \(uuid.prefix(8)) invalidated (client asked for PIN)")
      }
      pendingV4Client = client
      // The card reads its status from the link state: PIN wait IS the
      // authenticating state, nothing else marked it before.
      client.state = .authenticating
      pinEntryDeviceName = pendingAnnounced[uuid]?.name ?? client.name
      pinEntryDeviceUUID = uuid
      showPINEntry = true
    case "fail":
      lastError = String(localized: "Неверный PIN")
      fallthrough
    default:
      if status != "fail" { lastError = String(localized: "Неизвестный ответ авторизации: \(status)") }
    }
  }

  /// Same initial CONFIG ClientSession.authenticateV4 sends: extracted so a
  /// sibling (second-path) link can get its own CONFIG without re-running
  /// the whole authenticate fanfare (notification + pipeline claim).
  private func configFor(device: KnownDevice) -> ServerConfig {
    let outputSize = device.settings.outputSize(for: device)
    return ServerConfig(
      targetFps: device.settings.fps, bitrate: device.settings.bitrate,
      width: outputSize.width, height: outputSize.height,
      codec: device.settings.codec.resolve(for: device.info.decode))
  }

  func submitV4PIN(_ code: String) {
    guard let client = pendingV4Client else { return }
    server?.sendMessage(.pin(code: code), to: client)
  }
  func cancelV4PIN() {
    if let client = pendingV4Client { disconnectClient(client) }
    showPINEntry = false
    pinEntryDeviceUUID = nil
    pendingV4Client = nil
  }

  /// User bailed out of a pending connect (the X on a "Подключение…" card):
  /// drop any half-dialled links and clear the pending state so the card
  /// returns to "Подключить". Without a way out, a wedged attempt could only
  /// be abandoned by waiting out the whole retry budget.
  func cancelConnect(uuid: String) {
    let links = connectedClients.filter { $0.deviceUUID == uuid }
    if links.isEmpty {
      pendingAnnounced.removeValue(forKey: uuid)
      retriedConnects.remove(uuid)
    } else {
      links.forEach { disconnectClient($0) }
    }
  }

}

extension ServerController: NetworkServerDelegate {
  func server(_ server: NetworkServer, clientDidConnect client: ConnectedClient) {
    if let uuid = client.deviceUUID { retriedConnects.remove(uuid) }
    self.connectedClients.append(client)
    self.sessions[client.id] = ClientSession(client: client, server: server)

    // v4: an outgoing link we initiated gets its hello from US, right away,
    // with the token this client issued on a previous pairing. The card gets
    // its device description via the `device` message that follows the hello.
    if client.isOutgoing, let uuid = client.deviceUUID {
      let token = deviceManager.device(byId: uuid)?.authToken
      let name = Host.current().localizedName ?? "FUD"
      Log.info("[v4] link ready, sending hello (token \(token != nil ? "stored" : "none"))")
      server.sendMessage(.helloV4(name: name, token: token), to: client)
    }
  }

  func server(_ server: NetworkServer, clientDidDisconnect client: ConnectedClient) {
    let s = self.sessions[client.id]
    self.sessions.removeValue(forKey: client.id)
    self.connectedClients.removeAll { $0.id == client.id }
    if self.pendingV4Client?.id == client.id {
      self.showPINEntry = false
      self.pinEntryDeviceUUID = nil
      self.pendingV4Client = nil
    }
    // An outgoing link that died before pairing completed (e.g. the client
    // rejected the dial while busy) gets one silent redial; a deliberate
    // disconnect has already dropped the pendingAnnounced entry, so it
    // never lands here.
    if client.isOutgoing, let uuid = client.deviceUUID {
      _ = retryDial(uuid: uuid)
    }
    // Network drop: the client typically reconnects within ~2s, so the screen
    // gets the grace period instead of being torn down and rebuilt.
    self.teardownSessionForDisconnect(client, session: s, deliberate: false)
    self.disconnectDisplaysIfNoDevices()
    self.objectWillChange.send()
  }

  func serverDidRequestKeyframe(_ server: NetworkServer, client: ConnectedClient) {
    guard let uuid = client.deviceUUID else { return }
    // Only the link that owns the pipeline can produce one; a sibling link's
    // request still has to reach that pipeline.
    let coord = coordinator(for: uuid)
    Task { @MainActor [weak self] in
      guard let self, let ownerID = await coord.currentOwnerLink,
        let owner = self.sessions[ownerID], let p = owner.pipeline
      else { return }
      Log.debug("[Pipeline] keyframe requested by \(uuid.prefix(8)) - forcing one")
      p.requestKeyframe()
    }
  }

  func server(
    _ server: NetworkServer, client: ConnectedClient, didReceiveStats stats: ClientStats
  ) {
    // The stats arrive on the link the video's UDP socket belongs to, which
    // with USB + Wi-Fi is not necessarily the link that owns the pipeline
    // (that one is whichever authenticated first). Route to the device's
    // running pipeline, wherever it lives.
    let pipeline =
      sessions[client.id]?.pipeline
      ?? sessions.values.first {
        $0.client.deviceUUID == client.deviceUUID && $0.pipeline != nil
      }?.pipeline
    pipeline?.handleClientStats(stats)
  }

  func server(
    _ server: NetworkServer, client: ConnectedClient,
    didReceiveAuthStatus status: String, token: String?
  ) {
    handleV4Auth(status, token: token, client: client)
  }

  func server(
    _ server: NetworkServer, client: ConnectedClient, didReceiveDevice info: DeviceInfo
  ) {
    var uuid = client.deviceUUID
    // Manual connect-by-IP: swap the "manual:ip" placeholder for the real
    // uuid the client just sent (clients predating that field stay keyed
    // under the placeholder and can only pair, not reuse a stored token).
    if let temp = uuid, temp.hasPrefix(Self.manualPrefix),
      let real = info.uuid, !real.isEmpty
    {
      server.rekeyDeviceUUID(of: client, to: real)
      if let announced = pendingAnnounced.removeValue(forKey: temp) {
        pendingAnnounced[real] = AnnouncedClient(
          uuid: real, name: announced.name, endpoint: announced.endpoint,
          port: announced.port, info: announced.info, manual: true,
          hasUSB: temp.hasPrefix("manual:169.254."), firstSeen: announced.firstSeen)
      }
      uuid = real
    }
    guard let uuid else { return }
    // Ordered on the same TCP stream: hello -> device -> auth, so by the
    // time auth.ok lands this is already here for the pipeline and the card.
    pendingAnnounced[uuid]?.info = info
    let existing = deviceManager.device(byId: uuid)
    // The Bonjour service name is the one the user can set in the client
    // app, so it wins for announced devices; manual links only have the
    // OS-reported name from the device message.
    let reported =
      pendingAnnounced[uuid]?.manual == true
      ? info.name
      : (pendingAnnounced[uuid]?.name ?? existing?.reportedName ?? info.name)
    client.device = KnownDevice(
      id: uuid, authToken: existing?.authToken ?? "",
      customName: existing?.customName, reportedName: reported, info: info,
      settings: existing?.settings ?? DeviceStreamSettings(), lastConnected: Date())
    objectWillChange.send()
  }

  func server(_ server: NetworkServer, clientFailedToConnect client: ConnectedClient) {
    Log.warn("[v4] path to \(client.deviceUUID ?? "?") failed")
    // Multi-path dial: one dead interface (USB unplugged, Wi-Fi down) is
    // expected while the sibling path connects. The delayed verdict in
    // scheduleConnectCheck() owns retry + error - never here, or the first
    // dead path would redial/error while the good one is still dialling.
    // Only clean up PIN state if THIS client was the one waiting for a code.
    if pendingV4Client?.id == client.id {
      showPINEntry = false
      pinEntryDeviceUUID = nil
      pendingV4Client = nil
    }
  }
}
