
import CoreVideo
import Foundation

#if canImport(ScreenCaptureKit)
import ScreenCaptureKit

@available(macOS 12.3, *)
class ScreenCapturerSCKit: NSObject, ScreenCapturing, SCStreamOutput {
    private let displayID: CGDirectDisplayID
    private var stream: SCStream?
    private var stopped = false
    private var config: CaptureConfig?
    private let syncQueue = DispatchQueue(label: "sckit.sync")
    var onFrame: ((CVPixelBuffer) -> Void)?

    init(displayID: CGDirectDisplayID) { self.displayID = displayID }

    func start(config: CaptureConfig, completion: @escaping (Error?) -> Void) {
        self.config = config
        Task {
            do {
                // A virtual display that CoreGraphics just created lags one
                // snapshot behind: its displayID is already valid, but
                // SCShareableContent does not list it yet. That gap was the
                // "Display N not found" failure on every capture restart, so
                // poll briefly instead of failing on the first snapshot.
                var display: SCDisplay?
                for attempt in 0..<10 {
                    let content = try await SCShareableContent.excludingDesktopWindows(
                        false, onScreenWindowsOnly: true)
                    display = content.displays.first(where: { $0.displayID == self.displayID })
                    if display != nil { break }
                    if attempt < 9 { try? await Task.sleep(for: .milliseconds(200)) }
                }
                guard let display else {
                    await MainActor.run { completion(CaptureError.displayNotFound(displayID: self.displayID)) }
                    return
                }
                let filter = SCContentFilter(display: display, excludingWindows: [])
                let streamConfig = SCStreamConfiguration()
                streamConfig.width = config.width
                streamConfig.height = config.height
                streamConfig.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(config.fps))
                streamConfig.pixelFormat = config.pixelFormat
                streamConfig.showsCursor = true
                if #available(macOS 13.0, *) { streamConfig.queueDepth = 3 }

                let newStream = SCStream(filter: filter, configuration: streamConfig, delegate: nil)
                try newStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: .global(qos: .userInteractive))
                try await newStream.startCapture()

                // stop() may have been called while startCapture was in
                // flight (stream was still nil then, so stop had nothing to
                // cancel) - if so, tear this capture down instead of leaving
                // an orphaned SCStream running forever.
                let alreadyStopped = self.syncQueue.sync { () -> Bool in
                    if self.stopped { return true }
                    self.stream = newStream
                    return false
                }
                if alreadyStopped {
                    try? await newStream.stopCapture()
                }
                await MainActor.run { completion(nil) }
            } catch { await MainActor.run { completion(error) } }
        }
    }

    func stop(completion: @escaping () -> Void) {
        let currentStream: SCStream? = syncQueue.sync {
            stopped = true
            let s = stream
            stream = nil
            return s
        }
        guard let s = currentStream else { completion(); return }
        Task {
            try? await s.stopCapture()
            await MainActor.run { completion() }
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, let pb = sampleBuffer.imageBuffer else { return }
        onFrame?(pb)
    }
}
#endif
