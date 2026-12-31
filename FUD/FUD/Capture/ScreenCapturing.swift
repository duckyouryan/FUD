import CoreVideo
import Foundation

struct CaptureConfig {
    let width: Int, height: Int, fps: Int, pixelFormat: OSType
    static func from(_ settings: StreamSettings) -> CaptureConfig {
        // NV12 ('420v') instead of BGRA: it's the H.264 encoder's native
        // input, so VideoToolbox skips a colorspace conversion and the
        // capture->encode path moves 1.5 bytes/pixel instead of 4.
        CaptureConfig(
            width: settings.outputWidth, height: settings.outputHeight, fps: settings.fps,
            pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
    }
}

protocol ScreenCapturing {
    var onFrame: ((CVPixelBuffer) -> Void)? { get set }
    func start(config: CaptureConfig, completion: @escaping (Error?) -> Void)
    // completion fires once capture has actually torn down. For
    // ScreenCaptureKit this is asynchronous (SCStream.stopCapture() is not
    // instantaneous) - starting a new capture session for the same display
    // before the old one's stop completes corrupts both. CGDisplayStream's
    // stop() is synchronous, so it just calls completion immediately.
    func stop(completion: @escaping () -> Void)
}
