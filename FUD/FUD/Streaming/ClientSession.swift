import Combine
import CoreGraphics
import Foundation

class ClientSession: ObservableObject {
  let client: ConnectedClient
  @Published var device: KnownDevice?
  @Published var pipeline: StreamingPipeline?
  @Published var displayID: CGDirectDisplayID?
  @Published var lastError: String?
  private weak var server: NetworkServer?

  init(client: ConnectedClient, server: NetworkServer) {
    self.client = client
    self.server = server
  }

  // The auth OK already came FROM the client (v4: it is the one that
  // approves or rejects now), so nothing is sent back. Everything else is
  // the same: attach the device, persist it, show the notification, push the
  // initial config so the client opens UDP.
  func authenticateV4(device: KnownDevice) {
    ServerController.shared.deviceDidReturn(device.id)
    self.device = device
    client.device = device
    client.state = .authenticated
    lastError = nil
    DeviceManager.shared.addOrUpdate(device)
    DeviceManager.shared.updateLastConnected(for: device.id)

    Task { @MainActor in
      NotificationService.shared.notifyClientConnected(
        name: device.name, via: client.connectionType)
    }

    if let server = server {
      let outputSize = device.settings.outputSize(for: device)
      server.sendConfig(
        ServerConfig(
          targetFps: device.settings.fps, bitrate: device.settings.bitrate,
          width: outputSize.width, height: outputSize.height,
          codec: device.settings.codec.resolve(for: device.info.decode)), to: client)
    }
  }

  // Starts the capture/encode pipeline for this link. Must only be called
  // once it's safe to do so for the device (see DeviceCoordinator) - calling
  // this while a previous pipeline for the same virtual display hasn't
  // finished stopping corrupts both (ScreenCaptureKit's stopCapture() is
  // asynchronous).
  //
  // Plain `async` rather than a background-queue-plus-completion dance: the
  // awaits below (BetterDisplay's HTTP round trip) already suspend instead
  // of blocking, so there's nothing a manual thread hop would buy here - see
  // Cleanup.md #1. Returns whether a pipeline actually ended up running, so
  // callers (see `DeviceCoordinator`) can tell a real start from one that
  // silently failed the BetterDisplay round trip - instead of just hoping.
  @discardableResult
  func beginPipeline(device: KnownDevice) async -> Bool {
    // Resolved per call, not captured: the user can switch backends between
    // one pipeline start and the next (see ServerController.displays).
    let displays = ServerController.shared.displays
    // The availability probe is async, so a device connecting in the first
    // seconds after launch - or right after a provider switch - used to find
    // `isAvailable` false and silently never get a pipeline.
    if !displays.isAvailable { await displays.refreshAvailability() }
    guard displays.isAvailable else {
      Log.error("[Session] display provider "
        + "\(ServerController.shared.displayProvider.label) is not available")
      return false
    }
    guard let did = await displays.ensureDisplay(for: device) else {
      Log.error("[Session] no virtual display for \(device.name) "
        + "(\(device.deviceModel), \(device.betterDisplayName)) - BetterDisplay "
        + "returned no usable displayID")
      lastError = "Failed to create virtual display"
      return false
    }
    guard client.state == .authenticated else { return false }
    startStreaming(displayID: did)
    return true
  }

  func startStreaming(displayID: CGDirectDisplayID) {
    guard let device = device, let server = server else { return }
    self.displayID = displayID
    client.displayID = displayID
    let s = makeSettings(device, displayID)
    let p = StreamingPipeline(settings: s, client: client, server: server)
    pipeline = p
    client.pipeline = p
    p.delegate = self
    p.start()
    client.state = .streaming
  }

  // completion fires once capture has actually torn down - callers that
  // want to start a new pipeline for the same display right after (e.g.
  // handing streaming off to a sibling TCP link) must wait for it.
  func stopStreaming(completion: @escaping () -> Void = {}) {
    let p = pipeline
    pipeline = nil
    client.pipeline = nil
    if client.state == .streaming { client.state = .authenticated }
    if let p = p { p.stop(completion: completion) } else { completion() }
  }

  /// Rename the device as it appears here. nil restores the default (the
  /// announced name, then the model identifier). The name is ours, not the
  /// client's: since iOS 16 the OS reports the model instead of the user-set
  /// name, so a name taken from the wire would be overwritten with "iPhone"
  /// on the next hello.
  func rename(_ newName: String?) {
    guard var d = device else { return }
    d.customName = newName
    device = d
    client.device = d
    DeviceManager.shared.addOrUpdate(d)
  }

  func updateSettings(_ new: DeviceStreamSettings) {
    guard var d = device else { return }
    let old = d.settings
    d.settings = new
    device = d
    client.device = d
    DeviceManager.shared.updateSettings(for: d.id, settings: new)
    guard let p = pipeline, p.isRunning, let did = displayID else { return }

    // Output size and codec need a new capture session + encoder (the codec is
    // fixed for the lifetime of a VTCompressionSession). Bitrate and mode go
    // in live, so changing them doesn't stutter the stream. fps also has to
    // take the restart path: the frame rate lives in the capturer's
    // minimumFrameInterval, and the "live" updateFPS only retags encoder
    // metadata - the stream kept coming at the capture-time rate.
    if new.scaleFactor != old.scaleFactor || new.codec != old.codec || new.fps != old.fps {
      p.restartCapture(with: makeSettings(d, did))
    } else {
      p.applyLiveSettings(bitrate: new.bitrate, autoBitrate: new.autoBitrate, fps: new.fps)
    }
  }

  func updateSettingsAndRecreateDisplay(_ new: DeviceStreamSettings) {
    guard var d = device else { return }
    let was = pipeline?.isRunning ?? false
    if was { server?.sendMessage(.streamRestarting, to: client) }
    d.settings = new
    device = d
    client.device = d
    DeviceManager.shared.updateSettings(for: d.id, settings: new)
    let dev = d
    // Wait for the capture's async teardown before touching the virtual
    // display - deleting/recreating it while the old ScreenCaptureKit stop
    // was still in flight corrupted both sessions.
    Task { [weak self] in
      await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
        guard let self else { cont.resume(); return }
        self.stopStreaming { cont.resume() }
      }
      // Reshape in place. Deleting and recreating gave the screen a new
      // displayID and made macOS re-lay-out every desktop; only fall back to
      // a full create when the screen genuinely isn't there.
      let displays = ServerController.shared.displays
      if await !displays.updateDisplay(for: dev) {
        await displays.deleteDisplay(for: dev)
        try? await Task.sleep(for: .seconds(0.5))
      }
      guard was else { return }
      if let did = await displays.ensureDisplay(for: dev) {
        self?.startStreaming(displayID: did)
      }
    }
  }

  private func makeSettings(_ d: KnownDevice, _ did: CGDirectDisplayID) -> StreamSettings {
    var s = StreamSettings()
    s.displayID = did
    // The panel's shape, not the virtual display's backing store. Those are
    // the same thing until the work-area knob (`displayScale`) makes the
    // desktop bigger, and encoding that surplus is pure waste: the device
    // cannot show more pixels than it has, but it does have to decode them.
    // ScreenCaptureKit downscales the desktop into this buffer.
    let target = d.streamResolution
    s.nativeWidth = target.width
    s.nativeHeight = target.height
    s.fps = d.settings.fps
    s.scaleFactor = d.settings.scaleFactor
    s.autoBitrate = d.settings.autoBitrate
    // In auto mode the stored number is an upper bound, so start conservatively
    // and let the loop climb; otherwise it is the target itself.
    s.bitrate = d.settings.autoBitrate
        ? min(d.settings.bitrate, 5_000_000) : d.settings.bitrate
    s.capBps = Bitrate.burstCap(for: s.bitrate)

    s.codec = d.settings.codec.resolve(for: d.info.decode)

    let isUSB = client.connectionType.contains("USB")
    s.backend = ServerController.shared.resolveBackend(isUSB: isUSB)
    return s
  }
}

extension ClientSession: StreamingPipelineDelegate {
  func pipelineDidStart(_ p: StreamingPipeline) {}
  func pipelineDidStop(_ p: StreamingPipeline) {}
  func pipeline(_ p: StreamingPipeline, clientDidConnect: Bool) {}
  func pipeline(_ p: StreamingPipeline, didEncounterError e: Error) {
    DispatchQueue.main.async { [weak self] in self?.lastError = e.localizedDescription }
  }
}
