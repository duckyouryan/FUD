
import Foundation

protocol StreamingPipelineDelegate: AnyObject {
    func pipelineDidStart(_ p: StreamingPipeline)
    func pipelineDidStop(_ p: StreamingPipeline)
    func pipeline(_ p: StreamingPipeline, clientDidConnect: Bool)
    func pipeline(_ p: StreamingPipeline, didEncounterError: Error)
}

/// Frames handed to the network, counted where they are produced (an encoder
/// callback thread) and read from the MainActor once a second - hence the lock
/// rather than a plain counter.
nonisolated final class FrameCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    private var since = Date()

    func increment() {
        lock.lock()
        count += 1
        lock.unlock()
    }

    /// Frames per second since the previous call, and starts a new window.
    func takeRate() -> Int {
        lock.lock()
        let now = Date()
        let elapsed = max(0.001, now.timeIntervalSince(since))
        let c = count
        count = 0
        since = now
        lock.unlock()
        return Int((Double(c) / elapsed).rounded())
    }
}

class StreamingPipeline {
    weak var delegate: StreamingPipelineDelegate?
    private var settings: StreamSettings
    private var capturer: ScreenCapturing?
    private var encoder: (any VideoEncoding)?
    private weak var client: ConnectedClient?
    private weak var server: NetworkServer?
    private(set) var isRunning = false

    private var origFps: Int = 60

    private var rateController: RateController
    /// What we actually put on the wire, which is what the client's frame rate
    /// has to be compared against - the target says nothing about how many
    /// frames a mostly-static screen or a 30fps video produced.
    private let sentFrames = FrameCounter()

    init(settings: StreamSettings, client: ConnectedClient, server: NetworkServer) {
        self.settings = settings; self.client = client; self.server = server
        self.rateController = StreamingPipeline.makeController(settings)
    }

    // Auto: the loop owns the bitrate itself, bounded by the user's "no more
    // than" number. Fixed preset: the user's number stays put and the loop
    // only moves the ceiling, which starts at the burst guard.
    private static func makeController(_ s: StreamSettings) -> RateController {
        s.autoBitrate
            ? RateController(ceiling: s.bitrate, start: min(s.bitrate, 5_000_000))
            : RateController(ceiling: Bitrate.burstCap(for: s.bitrate))
    }

    func start() {
        guard !isRunning else { return }
        if let e = settings.validate() { delegate?.pipeline(self, didEncounterError: PipelineError.config(e)); return }
        origFps = settings.fps
        startCap(); isRunning = true; delegate?.pipelineDidStart(self); sendCfg()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.encoder?.forceKeyframe() }
    }

    // completion fires once the underlying capture has actually torn down
    // (see ScreenCapturing.stop) - callers that want to start a new pipeline
    // for the same display right after stopping this one (e.g. handing
    // streaming off to a sibling TCP link) must wait for it, otherwise the
    // new ScreenCaptureKit session races the old one's still-in-flight stop
    // and both end up broken ("stream output NOT found", stuck at 0 fps).
    func stop(completion: @escaping () -> Void = {}) {
        guard isRunning else { completion(); return }
        isRunning = false
        stopCap {
            completion()
        }
        delegate?.pipelineDidStop(self)
    }

    func restartCapture(with s: StreamSettings) {
        guard isRunning else { return }
        if let e = s.validate() { delegate?.pipeline(self, didEncounterError: PipelineError.config(e)); return }
        settings = s; origFps = s.fps
        announceRestart()
        stopCap { [weak self] in
            guard let self = self else { return }
            self.startCap()
            self.encoder?.forceKeyframe()
            self.sendCfg()
        }
    }

    // Current/target values for the UI.
    var targetFps: Int { origFps }
    var currentBitrate: Int { settings.bitrate }
    var currentCapBps: Int { settings.capBps }
    var isAutoBitrate: Bool { settings.autoBitrate }
    /// Set when the control loop last moved the rate, so the UI can say which
    /// of the two very different reasons is holding the stream down instead of
    /// blaming the network for everything.
    private(set) var lastLimitReason: RateController.Reason?

    /// Why the ceiling sits below the requested bitrate, or nil when it doesn't.
    var limitReason: RateController.Reason? {
        guard !settings.autoBitrate, settings.capBps < settings.bitrate else { return nil }
        return lastLimitReason
    }
    var currentBackend: EncoderBackend { settings.backend }
    var currentCodec: VideoCodec { settings.codec }
    var currentScale: Double { settings.scaleFactor }
    var currentOutputSize: (width: Int, height: Int) { (settings.outputWidth, settings.outputHeight) }

    // One control loop drives everything. Which knob it turns depends on the
    // mode (see updateCap). The old fps/scale auto-degradation is gone: it
    // restarted the capture to change scale, which was far more disruptive
    // than whatever it saved.
    func handleClientStats(_ st: ClientStats) {
        updateCap(from: st)
    }

    private func updateCap(from st: ClientStats) {
        guard let (v, reason) = rateController.update(
            st, sentFps: sentFrames.takeRate(), targetFps: origFps)
        else { return }
        if reason != .headroom { lastLimitReason = reason } else if v >= settings.bitrate {
            lastLimitReason = nil
        }
        if settings.autoBitrate {
            // The loop owns the target; the ceiling follows it as a burst guard.
            settings.bitrate = v
            settings.capBps = Bitrate.burstCap(for: v)
            encoder?.updateBitrate(v)
            encoder?.updateCap(settings.capBps)
        } else {
            // The user's target stays; only the ceiling moves with the link.
            settings.capBps = v
            encoder?.updateCap(v)
        }
        // Tell the client too, otherwise its overlay keeps showing whatever
        // numbers were in the initial CONFIG while the real ones drift away.
        sendCfg()
        // The reason is the point of the line: "went down" alone never said
        // whether the link was congested or the device simply couldn't decode
        // fast enough, and those call for completely different responses.
        Log.info(
            "[Pipeline] \(settings.autoBitrate ? "bitrate" : "cap") -> "
                + Bitrate.mbpsText(v) + " (\(reason.rawValue);"
                + " loss \(String(format: "%.1f", st.lossRate * 100))%,"
                + " net \(String(format: "%.1f", st.netMs))ms,"
                + " dec \(String(format: "%.1f", st.decodeMs))ms)")
    }

    /// The client lost a frame and needs a fresh reference picture.
    func requestKeyframe() {
        guard isRunning else { return }
        encoder?.forceKeyframe()
    }

    /// Bitrate/mode changed from the settings window - applied live, no restart.
    func applyLiveSettings(bitrate: Int, autoBitrate: Bool, fps: Int) {
        var changed = false
        if bitrate != settings.bitrate || autoBitrate != settings.autoBitrate {
            settings.bitrate = bitrate
            settings.autoBitrate = autoBitrate
            rateController = StreamingPipeline.makeController(settings)
            settings.capBps = autoBitrate
                ? Bitrate.burstCap(for: rateController.value) : Bitrate.burstCap(for: bitrate)
            encoder?.updateBitrate(autoBitrate ? rateController.value : bitrate)
            encoder?.updateCap(settings.capBps)
            changed = true
        }
        if fps != settings.fps {
            settings.fps = fps
            origFps = fps
            encoder?.updateFPS(fps)
            changed = true
        }
        if changed { sendCfg() }
    }

    private func announceRestart() {
        guard let c = client, let s = server else { return }
        s.sendMessage(.streamRestarting, to: c)
    }

    private func startCap() {
        let e = EncoderFactory.make(backend: settings.backend, settings: settings); encoder = e
        let counter = sentFrames
        e.onEncodedData = { [weak self] d in
            guard let c = self?.client, let s = self?.server else { return }
            counter.increment()
            s.send(d, to: c)
        }
        var c = ScreenCapturerFactory.makeCapturer(displayID: settings.displayID)
        c.onFrame = { [weak e] pb in e?.encode(pb) }
        c.start(config: CaptureConfig.from(settings)) { [weak self] err in
            guard let err = err, let self = self else { return }
            // Was `self!` inside a [weak self] block: stopping the pipeline
            // while ScreenCaptureKit's async start was still in flight - which
            // is exactly when start reports an error - trapped on nil.
            Log.error("[Pipeline] capture failed to start on display "
                + "\(self.settings.displayID): \(err.localizedDescription)")
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                self.delegate?.pipeline(self, didEncounterError: err)
            }
        }
        capturer = c
    }

    private func stopCap(completion: @escaping () -> Void = {}) {
        let c = capturer
        capturer = nil
        // Tear the encoder down explicitly so its session cannot outlive
        // the pipeline.
        encoder?.stop()
        encoder = nil
        if let c = c { c.stop(completion: completion) } else { completion() }
    }

    private func sendCfg() {
        guard let c = client, let s = server else { return }
        // Both numbers, in bits/sec: the client's overlay shows the target and
        // the ceiling side by side, which is the only way the difference
        // between "what I asked for" and "what the link allows" is visible.
        s.sendConfig(
            ServerConfig(
                targetFps: settings.fps, bitrate: settings.bitrate,
                width: settings.outputWidth, height: settings.outputHeight,
                cap: settings.capBps, codec: settings.codec), to: c)
    }
}

enum PipelineError: LocalizedError {
    case config(String)
    var errorDescription: String? { if case .config(let m) = self { return m }; return nil }
}
