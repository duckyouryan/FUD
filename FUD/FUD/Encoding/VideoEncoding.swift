import CoreVideo
import Foundation

// Common interface for the encoder backends. Both run on capture/encode
// background threads, hence nonisolated. All bitrates here are in BITS per
// second; the conversion to VideoToolbox's byte-based DataRateLimits happens
// inside the encoder.
nonisolated protocol VideoEncoding: AnyObject {
    var onEncodedData: ((Data) -> Void)? { get set }
    func encode(_ pixelBuffer: CVPixelBuffer)
    func forceKeyframe()
    func updateFPS(_ fps: Int)
    /// AverageBitRate: what the encoder aims for on average.
    func updateBitrate(_ bitsPerSec: Int)
    /// DataRateLimits: hard ceiling for any one-second window.
    func updateCap(_ bitsPerSec: Int)
    /// VideoToolbox stops asynchronously too: make teardown explicit so the
    /// session cannot outlive the pipeline.
    func stop()
}

extension VideoEncoding {
    func stop() {}
}

nonisolated enum EncoderFactory {
    static func make(backend: EncoderBackend, settings: StreamSettings) -> VideoEncoding {
        switch backend {
        case .videotoolbox: return VTVideoEncoder(settings: settings)
        }
    }
}

// AIMD loop, the same shape congestion control uses: cut hard when the link
// complains, creep back up when it doesn't.
//
// It drives exactly one value. In auto mode that's the bitrate target itself;
// with a fixed preset it's the network ceiling, leaving the user's target
// alone. Either way there is only ever one loop running, so nothing fights
// over the same knob.
nonisolated struct RateController {
    /// Why the value moved - the two causes call for different sized cuts and
    /// are worth telling apart in the log, which a single "it went down" line
    /// never allowed.
    enum Reason: String {
        case link = "канал"
        case device = "устройство"
        case headroom = "запас"
    }

    private(set) var ceiling: Int  // bits/sec, never exceeded
    let floor = Bitrate.minBps
    private(set) var value: Int
    private var goodStreak = 0
    /// Consecutive seconds the device has looked behind. Acting on a single
    /// window would react to one busy second of video; the device only gets
    /// throttled once it has been behind for this long.
    private var behindStreak = 0
    private static let behindWindowsBeforeActing = 6

    init(ceiling: Int, start: Int? = nil) {
        self.ceiling = ceiling
        self.value = min(ceiling, start ?? ceiling)
    }

    mutating func setCeiling(_ c: Int) {
        ceiling = max(floor, c)
        value = min(value, ceiling)
    }

    /// - Parameter sentFps: frames the server actually put on the wire during
    ///   the same second. The client's frame rate has to be judged against this
    ///   and not against the target: a 30fps video in a window means 30 frames
    ///   were sent, and a client decoding all 30 of them is not behind.
    ///
    /// Returns the new value and why it moved, or nil when it held.
    mutating func update(_ st: ClientStats, sentFps: Int, targetFps: Int)
        -> (value: Int, reason: Reason)?
    {
        let frameInterval = 1000.0 / Double(max(1, targetFps))

        // Reassembly time is the only signal here that is unambiguously about
        // the link: it measures how far apart one frame's packets arrived, so
        // stretching past a frame interval means they are queueing somewhere.
        let linkStretched = st.netMs > frameInterval * 1.5

        // Whether the device is the bottleneck is answered by two things it
        // now reports directly, and by comparing what came out of it with what
        // was sent to it - never by decode time, which is the depth of its
        // pipeline rather than its capacity (an iPad mini 2 showing 20ms of
        // decode while delivering 58 of 60 frames is perfectly healthy, and
        // reading that as "can't cope" is what drove the ceiling to its floor
        // and left it there).
        //
        //  - fewer frames came out than went in;
        //  - its decoder queue is backing up rather than draining;
        //  - and it had work essentially the whole second.
        //
        // All three together, because each alone has an innocent explanation:
        // fewer frames can mean a 30fps video, a backlog of one is just
        // pipelining, and a busy decoder is fine as long as it keeps up.
        let delivered = sentFps > 0 ? Double(st.fps) / Double(sentFps) : 1.0
        let deviceBusy =
            delivered < 0.85 && st.decoderBacklog >= 5 && st.decoderBusyPercent >= 80

        // Loss is NOT a link signal on its own, which is what this loop used to
        // assume. The client reports frames it failed to reassemble, and a
        // frame dies for two quite different reasons: a packet was dropped in
        // the network, or the device never drained its receive buffer in time
        // because its CPU was busy decoding. On a weak device (A7 decoding HEVC
        // in software) the second is routine. So loss only counts against the
        // link when the link also looks slow, or when the device is keeping up
        // and therefore cannot be the one dropping them.
        let lossy = st.lossRate > 0.1
        let blameLink = linkStretched || (lossy && !deviceBusy)

        if blameLink {
            goodStreak = 0
            behindStreak = 0
            let next = max(floor, Int(Double(value) * 0.7))
            guard next != value else { return nil }
            value = next
            return (value, .link)
        }

        if deviceBusy || lossy {
            goodStreak = 0
            behindStreak += 1
            // Only after several seconds of it, and then only a nudge. Fewer
            // bits do give a struggling decoder less to parse, but marginally:
            // the frame count and the resolution are what cost it, and neither
            // is this loop's to change.
            guard behindStreak >= Self.behindWindowsBeforeActing else { return nil }
            behindStreak = 0

            // Stops well short of the floor. Taking the picture down to
            // 0.5 Mbps because a device is slow trades one problem for a worse
            // one, and unlike congestion there is nothing on the other side
            // that will clear on its own - the device stays exactly as fast as
            // it was, so without a bound this walks all the way down and stays
            // there.
            let deviceFloor = max(floor, ceiling / 4)
            guard value > deviceFloor else { return nil }
            let next = max(deviceFloor, Int(Double(value) * 0.95))
            guard next != value else { return nil }
            value = next
            return (value, .device)
        }

        // Nothing wrong this second: the device gets the benefit of it too, so
        // a single bad window in the middle of a good stretch cannot accumulate
        // into a throttle.
        behindStreak = 0
        goodStreak += 1
        // Only climb while we're actually near the current value: on a static
        // screen almost nothing is sent, which is no evidence the link could
        // take more. Without this the value drifts up during idle and the next
        // burst slams into a wall.
        let utilisation = Double(st.throughputBps) * 8 / Double(max(1, value))
        guard goodStreak >= 2, utilisation > 0.6, value < ceiling else { return nil }
        goodStreak = 0
        value = min(ceiling, value + 1_500_000)
        return (value, .headroom)
    }
}
