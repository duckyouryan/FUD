import CoreVideo
import Foundation
import VideoToolbox

nonisolated final class VTVideoEncoder: VideoEncoding {
    private var session: VTCompressionSession?
    private let width: Int, height: Int, fps: Int
    let codec: VideoCodec
    private let initialBitrate: Int, initialCap: Int
    private var frameCount: Int64 = 0
    private var pendingKeyframe = false
    private let lock = NSLock()
    private var contextRef: UnsafeMutableRawPointer?

    var onEncodedData: ((Data) -> Void)?

    init(settings: StreamSettings) {
        self.width = settings.outputWidth
        self.height = settings.outputHeight
        self.fps = settings.fps
        self.codec = settings.codec
        self.initialBitrate = settings.bitrate
        self.initialCap = settings.capBps
        setupSession()
    }

    func forceKeyframe() { lock.lock(); pendingKeyframe = true; lock.unlock() }

    func updateBitrate(_ bitsPerSec: Int) {
        guard let session = session else { return }
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate,
                             value: bitsPerSec as CFNumber)
    }

    func updateCap(_ bitsPerSec: Int) {
        guard let session = session else { return }
        // DataRateLimits is [bytes, seconds]: a hard limit for any window of
        // that length. Measured to actually bind - unlike in Quality mode,
        // where it was silently ignored.
        let limits: [CFNumber] = [Double(bitsPerSec / 8) as CFNumber, 1.0 as CFNumber]
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_DataRateLimits,
                             value: limits as CFArray)
    }

    func updateFPS(_ newFPS: Int) {
        guard let session = session else { return }
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: newFPS as CFNumber)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: (newFPS * 2) as CFNumber)
    }

    func encode(_ pixelBuffer: CVPixelBuffer) {
        guard let session = session else { return }

        lock.lock()
        // PTS keeps the *original* fps as timescale even after updateFPS:
        // switching the timescale mid-stream would make PTS jump backwards.
        let pts = CMTime(value: frameCount, timescale: CMTimeScale(fps))
        frameCount += 1
        let needsKey = pendingKeyframe
        if needsKey { pendingKeyframe = false }
        lock.unlock()

        let frameProps: CFDictionary? = needsKey ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        VTCompressionSessionEncodeFrame(session, imageBuffer: pixelBuffer, presentationTimeStamp: pts,
                                        duration: CMTime(value: 1, timescale: CMTimeScale(fps)),
                                        frameProperties: frameProps, sourceFrameRefcon: nil, infoFlagsOut: nil)
    }

    private func setupSession() {
        let context = Unmanaged.passRetained(EncoderContext(self)).toOpaque()
        contextRef = context

        let codecType = codec == .hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264
        let status = VTCompressionSessionCreate(
            allocator: nil, width: Int32(width), height: Int32(height),
            codecType: codecType, encoderSpecification: nil,
            imageBufferAttributes: nil, compressedDataAllocator: nil,
            outputCallback: videoEncoderOutputCallback, refcon: context, compressionSessionOut: &session
        )
        guard status == noErr, let session = session else {
            // Silent before: the pipeline then ran with no encoder at all and
            // the client just never received a frame, with nothing in the log.
            Log.error("[Encoder] VTCompressionSessionCreate failed: OSStatus \(status) "
                + "(\(codec.label) \(width)x\(height))")
            Unmanaged<EncoderContext>.fromOpaque(context).release()
            contextRef = nil
            return
        }

        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        // AVC High / HEVC Main profile: ~10-15% fewer bits for the same
        // visual quality vs the respective baseline. Frame reordering
        // (B-frames) stays off either way - it would add latency.
        let profile = codec == .hevc ? kVTProfileLevel_HEVC_Main_AutoLevel : kVTProfileLevel_H264_High_AutoLevel
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: profile)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        // CABAC is an H.264-only knob (HEVC always uses CABAC); setting it on an
        // HEVC session is rejected, so only touch it for H.264.
        if codec == .avc {
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_H264EntropyMode, value: kVTH264EntropyMode_CABAC)
        }
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, value: kCFBooleanTrue)
        // Rate control: an average target plus a hard per-second ceiling.
        // kVTCompressionPropertyKey_Quality is deliberately NOT set - for
        // H.264 it is non-monotonic across its range AND it stops
        // DataRateLimits from binding at all (see vt_quality_test.swift).
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: (fps * 2) as CFNumber)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: fps as CFNumber)
        VTCompressionSessionPrepareToEncodeFrames(session)
        updateBitrate(initialBitrate)
        updateCap(initialCap)
    }

    func stop() {}

    deinit {
        // Drain in-flight async encodes before invalidating: releasing the
        // retained context while an output callback is still running would
        // let it read a freed EncoderContext.
        if let session = session {
            VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
            VTCompressionSessionInvalidate(session)
        }
        if let ref = contextRef { Unmanaged<EncoderContext>.fromOpaque(ref).release() }
    }
}

private nonisolated class EncoderContext {
    weak var encoder: VTVideoEncoder?
    init(_ encoder: VTVideoEncoder) { self.encoder = encoder }
}

private nonisolated func videoEncoderOutputCallback(
    outputCallbackRefCon: UnsafeMutableRawPointer?, sourceFrameRefCon: UnsafeMutableRawPointer?,
    status: OSStatus, infoFlags: VTEncodeInfoFlags, sampleBuffer: CMSampleBuffer?
) {
    guard status == noErr, let sampleBuffer = sampleBuffer, let refcon = outputCallbackRefCon else { return }
    let context = Unmanaged<EncoderContext>.fromOpaque(refcon).takeUnretainedValue()
    guard let encoder = context.encoder else { return }
    let nalData = extractNALUnits(from: sampleBuffer, codec: encoder.codec)
    guard !nalData.isEmpty else { return }
    var length = UInt32(nalData.count).bigEndian
    var packet = Data(bytes: &length, count: 4)
    packet.append(nalData)
    encoder.onEncodedData?(packet)
}

private nonisolated func extractNALUnits(from sampleBuffer: CMSampleBuffer, codec: VideoCodec) -> Data {
    var nalData = Data()
    let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]]
    let isKeyFrame = attachments?.first?[kCMSampleAttachmentKey_NotSync] == nil

    if isKeyFrame, let format = sampleBuffer.formatDescription {
        // H.264 carries two parameter sets (SPS, PPS), HEVC three
        // (VPS, SPS, PPS) - hence the count query rather than a fixed 2.
        let getParam: (CMFormatDescription, Int, UnsafeMutablePointer<UnsafePointer<UInt8>?>?, UnsafeMutablePointer<Int>?, UnsafeMutablePointer<Int>?) -> OSStatus = { fmt, idx, ptrOut, sizeOut, countOut in
            codec == .hevc
                ? CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fmt, parameterSetIndex: idx, parameterSetPointerOut: ptrOut, parameterSetSizeOut: sizeOut, parameterSetCountOut: countOut, nalUnitHeaderLengthOut: nil)
                : CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, parameterSetIndex: idx, parameterSetPointerOut: ptrOut, parameterSetSizeOut: sizeOut, parameterSetCountOut: countOut, nalUnitHeaderLengthOut: nil)
        }
        var paramCount = 0
        _ = getParam(format, 0, nil, nil, &paramCount)
        for i in 0..<paramCount {
            var paramPtr: UnsafePointer<UInt8>?
            var paramSize = 0
            _ = getParam(format, i, &paramPtr, &paramSize, nil)
            if let ptr = paramPtr {
                nalData.append(contentsOf: [0x00, 0x00, 0x00, 0x01])
                nalData.append(ptr, count: paramSize)
            }
        }
    }

    guard let dataBuffer = sampleBuffer.dataBuffer else { return nalData }
    var totalLength = 0
    var dataPointer: UnsafeMutablePointer<CChar>?
    CMBlockBufferGetDataPointer(dataBuffer, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &totalLength, dataPointerOut: &dataPointer)
    guard let ptr = dataPointer else { return nalData }

    var offset = 0
    while offset + 4 <= totalLength {
        var nalLength: UInt32 = 0
        memcpy(&nalLength, ptr + offset, 4)
        nalLength = CFSwapInt32BigToHost(nalLength)
        offset += 4
        guard offset + Int(nalLength) <= totalLength else { break }
        nalData.append(contentsOf: [0x00, 0x00, 0x00, 0x01])
        nalData.append(Data(bytes: ptr + offset, count: Int(nalLength)))
        offset += Int(nalLength)
    }
    return nalData
}
