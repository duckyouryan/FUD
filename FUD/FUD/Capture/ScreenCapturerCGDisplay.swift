import CoreGraphics
import CoreVideo
import Foundation
import IOSurface

class ScreenCapturerCGDisplay: ScreenCapturing {
    private let displayID: CGDirectDisplayID
    private var displayStream: CGDisplayStream?
    private let queue = DispatchQueue(label: "capture.cgdisplay", qos: .userInteractive)
    var onFrame: ((CVPixelBuffer) -> Void)?

    init(displayID: CGDirectDisplayID) { self.displayID = displayID }

    func start(config: CaptureConfig, completion: @escaping (Error?) -> Void) {
        let properties: [CFString: Any] = [
            CGDisplayStream.minimumFrameTime: 1.0 / Double(config.fps),
            CGDisplayStream.showCursor: kCFBooleanTrue as Any
        ]
        let handler: CGDisplayStreamFrameAvailableHandler = { [weak self] status, _, surface, _ in
            guard status == .frameComplete, let surface = surface else { return }
            if let pb = self?.createPixelBuffer(from: surface) { self?.onFrame?(pb) }
        }
        guard let stream = CGDisplayStream(dispatchQueueDisplay: displayID, outputWidth: config.width, outputHeight: config.height,
                                           pixelFormat: Int32(config.pixelFormat), properties: properties as CFDictionary, queue: queue, handler: handler) else {
            completion(CaptureError.failedToCreateStream(displayID: displayID)); return
        }
        let result = stream.start()
        if result != .success { completion(CaptureError.failedToStart(code: result.rawValue)); return }
        displayStream = stream
        completion(nil)
    }

    func stop(completion: @escaping () -> Void) {
        displayStream?.stop()
        displayStream = nil
        completion()
    }

    private func createPixelBuffer(from surface: IOSurfaceRef) -> CVPixelBuffer? {
        var pixelBuffer: Unmanaged<CVPixelBuffer>?
        let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary]
        let result = CVPixelBufferCreateWithIOSurface(kCFAllocatorDefault, surface, attrs as CFDictionary, &pixelBuffer)
        return result == kCVReturnSuccess ? pixelBuffer?.takeRetainedValue() : nil
    }
}

enum CaptureError: LocalizedError {
    case failedToCreateStream(displayID: CGDirectDisplayID)
    case failedToStart(code: Int32)
    case displayNotFound(displayID: CGDirectDisplayID)
    case permissionDenied

    var errorDescription: String? {
        switch self {
        case .failedToCreateStream(let id): return "Failed to create stream for display \(id)"
        case .failedToStart(let code): return "Failed to start capture (\(code))"
        case .displayNotFound(let id): return "Display \(id) not found"
        case .permissionDenied: return "Screen recording permission denied"
        }
    }
}
