#import "VideoDecoder.h"
#import "FileLogger.h"
#import "AVCDecoder.h"
#import "HEVCDecoder.h"
#import "VTShim.h"
#import <VideoToolbox/VideoToolbox.h>

typedef struct {
    void *decoder;
    VideoFrameTiming timing;
} DecodeContext;

@interface VideoDecoder ()
- (void)_frameReturned;
- (void)_noteCallbackError:(OSStatus)status;
@end

@implementation VideoDecoder {
    VTDecompressionSessionRef _session;
    CMVideoFormatDescriptionRef _formatDesc;
    // Parameter sets currently driving the session, in stream order.
    NSArray<NSData *> *_paramSets;

    // Decoder load, under _loadLock: written from the decode queue (submit)
    // and from VideoToolbox's callback thread (completion), read once a second
    // from main.
    NSLock *_loadLock;
    NSUInteger _inFlight;      // submitted, not yet returned
    NSUInteger _peakInFlight;  // high-water mark for this window
    CFAbsoluteTime _busySince; // when the decoder last went from idle to busy
    CFAbsoluteTime _busyAccum; // busy time already banked this window
    CFAbsoluteTime _windowStart;

    // Backpressure on the INPUT side, also under _loadLock: frames waiting
    // on _decodeQueue, and the drop-until-IDR state entered when that queue
    // outgrows latency we are willing to add. Queued frames are all
    // interdependent deltas - holding them buys nothing a keyframe would
    // not do better.
    NSUInteger _queuedFrames;
    BOOL _waitingForIDR;
    CFAbsoluteTime _overloadSince;  // when the queue first crossed the limit

    // Submit-cost telemetry (decode queue only, no lock): the old VT on
    // iOS <8 is suspected of blocking inside DecodeFrame when its internal
    // queue is full, which is invisible in every other stat we have.
    CFAbsoluteTime _submitAccum;
    CFAbsoluteTime _submitMax;
    NSUInteger _submitCount;
    CFAbsoluteTime _submitWindowStart;

    // Rate limit for rebuilding a malfunctioning VT session from the stored
    // parameter sets (decode queue only).
    CFAbsoluteTime _lastSessionRebuild;
}

+ (instancetype)decoderForCodec:(VideoCodecType)codec {
    return codec == VideoCodecTypeHEVC ? [HEVCDecoder new] : [AVCDecoder new];
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _decodeQueue = dispatch_queue_create("video.decoder", DISPATCH_QUEUE_SERIAL);
        _loadLock = [NSLock new];
        _windowStart = CFAbsoluteTimeGetCurrent();
        _dropsOnOverload = YES;
    }
    return self;
}

- (VideoCodecType)codec {
    [self doesNotRecognizeSelector:_cmd];  // subclass responsibility
    return VideoCodecTypeAVC;
}

- (void)decodeFrameData:(NSData *)data firstPacketTime:(CFAbsoluteTime)firstPacketTime {
    if (!data.length) return;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();

    [_loadLock lock];
    BOOL dropping = _waitingForIDR;
    // The limit guards latency, not correctness: 8 frames is ~130-260ms of
    // queueing. A mere crossing is not enough - a drain burst or a big
    // keyframe spikes the queue for a frame or two while the decoder is
    // perfectly fine. Only a queue that STAYS over the limit (~100ms) means
    // the decoder is genuinely behind, and only then is dropping deltas
    // until the next IDR cheaper than the latency we'd otherwise accrue.
    BOOL sustainedOverload = NO;
    if (_dropsOnOverload && _queuedFrames >= 8) {
        if (_overloadSince == 0)
            _overloadSince = now;
        sustainedOverload = (now - _overloadSince) > 0.1;
    } else {
        _overloadSince = 0;
    }
    [_loadLock unlock];

    if (sustainedOverload)
        dropping = YES;

    if (dropping) {
        if ([self _frameContainsKeyframeNAL:data]) {
            [_loadLock lock];
            _waitingForIDR = NO;
            [_loadLock unlock];
        } else {
            if (sustainedOverload)
                [self _enterDropMode];
            return;
        }
    }

    [_loadLock lock];
    _queuedFrames++;
    [_loadLock unlock];

    dispatch_async(_decodeQueue, ^{
        [self _decodeOnQueue:data firstPacketTime:firstPacketTime];
        [_loadLock lock];
        _queuedFrames--;
        [_loadLock unlock];
    });
}

- (void)_enterDropMode {
    BOOL wasWaiting;
    [_loadLock lock];
    wasWaiting = _waitingForIDR;
    _waitingForIDR = YES;
    [_loadLock unlock];
    if (wasWaiting)
        return;  // already asked; the request is rate-limited upstream too

    FLOG(@"[Decoder] queue over 8 frames for >100ms - dropping to next keyframe");
    id<VideoDecoderDelegate> delegate = self.delegate;
    dispatch_async(dispatch_get_main_queue(), ^{
        [delegate decoderNeedsKeyframe:self];
    });
}

// Cheap pre-scan used only in drop mode: does this Annex-B buffer carry a
// keyframe's parameter sets? The full parse happens later in _decodeOnQueue.
- (BOOL)_frameContainsKeyframeNAL:(NSData *)data {
    const uint8_t *bytes = data.bytes;
    NSUInteger length = data.length;
    for (NSUInteger i = _wirePrefixLength; i + 4 < length; i++) {
        BOOL sc4 = bytes[i] == 0 && bytes[i+1] == 0 && bytes[i+2] == 0 && bytes[i+3] == 1;
        BOOL sc3 = !sc4 && bytes[i] == 0 && bytes[i+1] == 0 && bytes[i+2] == 1;
        if (!sc4 && !sc3) continue;
        NSUInteger nalStart = i + (sc4 ? 4 : 3);
        if (nalStart >= length) break;
        BOOL isSPS = NO;
        if ([self kindOfNAL:bytes + nalStart length:length - nalStart isSPS:&isSPS]
                == VideoNALKindParameterSet && isSPS)
            return YES;
        i = nalStart;  // skip past this start code
    }
    return NO;
}

// One scan, zero per-NAL NSData: Annex-B start codes are located in place,
// parameter sets are copied (rare - keyframes only), and all slice NALs of
// the frame go into ONE length-prefixed block, submitted as a single sample
// (the canonical AVCC access unit) with a single DecodeFrame call.
- (void)_decodeOnQueue:(NSData *)data firstPacketTime:(CFAbsoluteTime)firstPacketTime {
    const uint8_t *bytes = data.bytes;
    NSUInteger length = data.length;
    if (length < 5) return;

    typedef struct { NSUInteger offset, length; } NALRange;
    NALRange slices[64];
    NSUInteger sliceCount = 0;
    NSMutableArray<NSData *> *paramSets = nil;
    BOOL haveSPS = NO;

    NSUInteger i = _wirePrefixLength;  // skip wire framing (4 for FUD, 0 for AirPlay)
    while (i + 2 < length) {
        NSInteger startCodeLen = 0;
        if (i + 3 < length && bytes[i] == 0 && bytes[i+1] == 0 && bytes[i+2] == 0 && bytes[i+3] == 1) {
            startCodeLen = 4;
        } else if (bytes[i] == 0 && bytes[i+1] == 0 && bytes[i+2] == 1) {
            startCodeLen = 3;
        }
        if (startCodeLen == 0) { i++; continue; }

        NSUInteger nalStart = i + startCodeLen;
        NSUInteger nalEnd = nalStart;
        while (nalEnd < length) {
            if (nalEnd + 3 < length && bytes[nalEnd] == 0 && bytes[nalEnd+1] == 0 && bytes[nalEnd+2] == 0 && bytes[nalEnd+3] == 1) break;
            if (nalEnd + 2 < length && bytes[nalEnd] == 0 && bytes[nalEnd+1] == 0 && bytes[nalEnd+2] == 1) break;
            nalEnd++;
        }
        i = nalEnd;
        if (nalEnd <= nalStart) continue;

        BOOL isSPS = NO;
        switch ([self kindOfNAL:bytes + nalStart length:nalEnd - nalStart isSPS:&isSPS]) {
            case VideoNALKindParameterSet:
                if (!paramSets) paramSets = [NSMutableArray new];
                [paramSets addObject:[NSData dataWithBytes:bytes + nalStart
                                                    length:nalEnd - nalStart]];
                if (isSPS) haveSPS = YES;
                break;
            case VideoNALKindSlice:
                if (sliceCount < 64) {
                    slices[sliceCount].offset = nalStart;
                    slices[sliceCount].length = nalEnd - nalStart;
                    sliceCount++;
                }
                break;
            case VideoNALKindIgnored:
                break;
        }
    }

    if (haveSPS) {
        id<VideoDecoderDelegate> delegate = self.delegate;
        dispatch_async(dispatch_get_main_queue(), ^{
            [delegate decoderDidReceiveKeyframe:self];
        });
    }

    // Parameter sets are kept in stream order - the CMVideoFormatDescription
    // constructors expect the canonical order the encoder emits them in.
    if (paramSets.count >= [self requiredParameterSetCount]
        && ![paramSets isEqualToArray:_paramSets]) {
        [self _updateSessionWithParamSets:paramSets];
    }

    if (sliceCount == 0 || !_session || !_formatDesc) {
        static BOOL loggedSilentDrop;
        if (!loggedSilentDrop) {
            loggedSilentDrop = YES;
            FLOG(@"[Decoder] silent drop: slices=%lu session=%p fmtDesc=%@ waitingForIDR=%d",
                 (unsigned long)sliceCount, _session,
                 _formatDesc ? @"yes" : @"no", _waitingForIDR);
        }
        return;
    }

    NSUInteger totalLength = 0;
    for (NSUInteger s = 0; s < sliceCount; s++)
        totalLength += 4 + slices[s].length;

    CMBlockBufferRef blockBuffer = NULL;
    OSStatus status = CMBlockBufferCreateWithMemoryBlock(
        NULL, NULL, totalLength, kCFAllocatorDefault, NULL, 0, totalLength, 0, &blockBuffer);
    if (status != noErr || !blockBuffer) return;

    NSUInteger off = 0;
    for (NSUInteger s = 0; s < sliceCount; s++) {
        uint32_t lengthBE = CFSwapInt32HostToBig((uint32_t)slices[s].length);
        CMBlockBufferReplaceDataBytes(&lengthBE, blockBuffer, off, 4);
        CMBlockBufferReplaceDataBytes(bytes + slices[s].offset, blockBuffer, off + 4, slices[s].length);
        off += 4 + slices[s].length;
    }

    CMSampleBufferRef sampleBuffer = NULL;
    size_t sampleSize = totalLength;
    status = CMSampleBufferCreate(
        kCFAllocatorDefault, blockBuffer, true, NULL, NULL,
        _formatDesc, 1, 0, NULL, 1, &sampleSize, &sampleBuffer);
    CFRelease(blockBuffer);
    if (status != noErr) {
        static BOOL loggedSB;
        if (!loggedSB) {
            loggedSB = YES;
            FLOG(@"[Decoder] CMSampleBufferCreate failed: %d", (int)status);
        }
        return;
    }

    [self _submitSampleBuffer:sampleBuffer firstPacketTime:firstPacketTime];
    CFRelease(sampleBuffer);
}

- (void)_updateSessionWithParamSets:(NSArray<NSData *> *)paramSets {
    _paramSets = [[NSArray alloc] initWithArray:paramSets copyItems:YES];

    if (_session) {
        VTShimDecompressionSessionInvalidate(_session);
        _session = NULL;
    }
    if (_formatDesc) {
        CFRelease(_formatDesc);
        _formatDesc = NULL;
    }

    // Below iOS 8 VideoToolbox is a private framework, reached through the
    // shim; on anything older than iOS ~4.3 there is no decoder at all.
    if (!VTShimAvailable()) {
        FLOG(@"[Decoder] VideoToolbox unavailable on this OS");
        return;
    }

    NSUInteger count = MIN(paramSets.count, (NSUInteger)4);
    const uint8_t *params[4];
    size_t sizes[4];
    for (NSUInteger i = 0; i < count; i++) {
        params[i] = paramSets[i].bytes;
        sizes[i] = paramSets[i].length;
    }

    OSStatus status = [self createFormatDescription:&_formatDesc
                                         parameters:params
                                              sizes:sizes
                                              count:count];
    if (status != noErr || !_formatDesc) {
        FLOG(@"[Decoder] Failed to create format description: %d", (int)status);
        _formatDesc = NULL;
        return;
    }

    CMVideoDimensions dims = CMVideoFormatDescriptionGetDimensions(_formatDesc);
    CGSize size = CGSizeMake(dims.width, dims.height);

    id<VideoDecoderDelegate> delegate = self.delegate;
    dispatch_async(dispatch_get_main_queue(), ^{
        [delegate decoder:self didChangeResolution:size];
    });

    // NV12 - the hardware decoder's native output. Requesting BGRA forced a
    // conversion and 4 bytes/pixel instead of 1.5 on every frame (12.6 MB vs
    // 4.7 MB at 2048x1536), which was a large chunk of the decode time on
    // A7-class devices. AVSampleBufferDisplayLayer displays NV12 natively.
    NSDictionary *destAttrs = @{
        (id)kCVPixelBufferPixelFormatTypeKey:
            @(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
    };

    VTDecompressionOutputCallbackRecord callback = {
        .decompressionOutputCallback = DecompressionCallback,
        .decompressionOutputRefCon = (__bridge void *)self
    };

    OSStatus sessionStatus = VTShimDecompressionSessionCreate(
            NULL, _formatDesc, NULL, (__bridge CFDictionaryRef)destAttrs, &callback, &_session);
    if (sessionStatus != noErr) {
        // Retry letting VT pick the output format itself - separates
        // "bad format description" from "bad destination attributes".
        sessionStatus = VTShimDecompressionSessionCreate(
            NULL, _formatDesc, NULL, NULL, &callback, &_session);
        FLOG(@"[Decoder] retry with default output attrs: %d",
             (int)sessionStatus);
    }
    if (sessionStatus != noErr) {
        FLOG(@"[Decoder] VTDecompressionSessionCreate failed: %d", (int)sessionStatus);
        // The parameter-set bytes tell us exactly what the encoder asked
        // for: -12913 (decoder not available now) on old hardware usually
        // means a profile/level above what the VXD accepts, or a malformed
        // avcC.
        for (NSUInteger pi = 0; pi < _paramSets.count; pi++) {
            NSData *ps = [_paramSets objectAtIndex:pi];
            NSMutableString *hex = [NSMutableString new];
            const uint8_t *b = ps.bytes;
            for (NSUInteger bi = 0; bi < MIN(ps.length, 32); bi++)
                [hex appendFormat:@"%02x", b[bi]];
            FLOG(@"[Decoder] paramSet[%lu] (%lu bytes): %@",
                 (unsigned long)pi, (unsigned long)ps.length, hex);
        }
        _session = NULL;
    } else {
        FLOG(@"[Decoder] VT session created (%dx%d)", (int)size.width,
                (int)size.height);
    }
}

// Owns nothing: the caller releases sampleBuffer. The decode callback holds
// whatever it needs through the session.
- (void)_submitSampleBuffer:(CMSampleBufferRef)sampleBuffer firstPacketTime:(CFAbsoluteTime)firstPacketTime {
    DecodeContext *ctx = malloc(sizeof(DecodeContext));
    // Retain: async decompression can outlive the decoder; an unretained
    // pointer here was a use-after-free when the callback fired after dealloc.
    ctx->decoder = (__bridge_retained void *)self;
    ctx->timing.firstPacket = firstPacketTime;
    // Taken here rather than when the frame was queued: this method already
    // ran the wait on _decodeQueue, so measuring from further back would
    // fold the backlog into what is reported as decode time.
    ctx->timing.submitted = CFAbsoluteTimeGetCurrent();

    uint32_t infoFlags = 0;
    CFAbsoluteTime submitStart = CFAbsoluteTimeGetCurrent();
    OSStatus decodeStatus = VTShimDecompressionSessionDecodeFrame(
        _session, sampleBuffer, kVTDecodeFrame_EnableAsynchronousDecompression, ctx, &infoFlags);
    CFAbsoluteTime submitCost = CFAbsoluteTimeGetCurrent() - submitStart;

    // Decode queue only: is the old VT blocking us on submission? A healthy
    // async session returns in microseconds; a full internal queue on iOS 6
    // would show up here as multi-ms submits.
    _submitAccum += submitCost;
    _submitCount++;
    if (submitCost > _submitMax) _submitMax = submitCost;
    if (submitStart - _submitWindowStart >= 1.0) {
        if (_submitMax > 0.05) {
            FLOG(@"[Decoder] submit avg %.2fms max %.2fms over %lu frames",
                 _submitAccum / _submitCount * 1000.0, _submitMax * 1000.0,
                 (unsigned long)_submitCount);
        }
        _submitAccum = 0;
        _submitMax = 0;
        _submitCount = 0;
        _submitWindowStart = submitStart;
    }

    if (decodeStatus != noErr) {
        static BOOL loggedDecode;
        if (!loggedDecode) {
            loggedDecode = YES;
            FLOG(@"[Decoder] DecodeFrame failed: %d", (int)decodeStatus);
        }
        // Submission failed - the output callback will not fire for this
        // frame, so release the context here or it leaks.
        CFRelease(ctx->decoder);
        free(ctx);
        [self _sessionDied:decodeStatus];
    } else {
        // Counted only on a successful submission, so the backlog can never
        // drift up on frames that will never come back.
        [self _frameSubmitted];
    }
}

- (void)_frameSubmitted {
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    [_loadLock lock];
    if (_inFlight == 0) _busySince = now;  // idle -> busy
    _inFlight++;
    if (_inFlight > _peakInFlight) _peakInFlight = _inFlight;
    [_loadLock unlock];
}

- (void)_frameReturned {
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    [_loadLock lock];
    if (_inFlight > 0) _inFlight--;
    if (_inFlight == 0 && _busySince > 0) {  // busy -> idle, bank the interval
        _busyAccum += now - _busySince;
        _busySince = 0;
    }
    [_loadLock unlock];
}

// The VT session is malfunctioning (e.g. -12903 once the app resumes from
// suspension) and will never decode again. Rebuild it from the stored
// parameter sets right away - AirPlay only sends SPS/PPS at stream start,
// so waiting for them to reappear would mean a dead decoder until reconnect.
// Runs on _decodeQueue, which owns _session/_paramSets.
- (void)_sessionDied:(OSStatus)status {
    if (_session) {
        VTShimDecompressionSessionInvalidate(_session);
        _session = NULL;
    }
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (_paramSets.count > 0 && now - _lastSessionRebuild > 1.0) {
        _lastSessionRebuild = now;
        FLOG(@"[Decoder] decode error %d - rebuilding VT session from stored parameter sets",
             (int)status);
        [self _updateSessionWithParamSets:_paramSets];
    }
    // The reference chain is gone either way: ask upstream for an IDR.
    id<VideoDecoderDelegate> delegate = self.delegate;
    dispatch_async(dispatch_get_main_queue(), ^{
        [delegate decoderNeedsKeyframe:self];
    });
}

// Decode errors also arrive asynchronously, on the VT callback thread; the
// session itself lives on _decodeQueue, so the rebuild hops there.
- (void)_noteCallbackError:(OSStatus)status {
    if (status == -12909) {  // reference missing: content gap, not a dead session
        id<VideoDecoderDelegate> delegate = self.delegate;
        dispatch_async(dispatch_get_main_queue(), ^{
            [delegate decoderNeedsKeyframe:self];
        });
        return;
    }
    dispatch_async(_decodeQueue, ^{
        [self _sessionDied:status];
    });
}

- (VideoDecoderLoad)takeLoadSnapshot {
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    VideoDecoderLoad load = {0, 0};
    [_loadLock lock];
    CFAbsoluteTime elapsed = now - _windowStart;
    // A frame still in flight has been busy since it was submitted, so count
    // the open interval too - otherwise a decoder that never goes idle reports
    // 0% busy, which is exactly backwards.
    CFAbsoluteTime busy = _busyAccum + (_busySince > 0 ? now - _busySince : 0);
    if (elapsed > 0) {
        double pct = busy / elapsed * 100.0;
        load.busyPercent = (uint8_t)(pct > 100 ? 100 : (pct < 0 ? 0 : pct + 0.5));
    }
    load.peakBacklog = (uint8_t)(_peakInFlight > 255 ? 255 : _peakInFlight);

    _windowStart = now;
    _busyAccum = 0;
    if (_busySince > 0) _busySince = now;  // still busy: restart its interval
    _peakInFlight = _inFlight;             // carry the current depth into the new window
    [_loadLock unlock];
    return load;
}

static void DecompressionCallback(
    void *refCon,
    void *sourceFrameRefCon,
    OSStatus status,
    VTDecodeInfoFlags flags,
    CVImageBufferRef imageBuffer,
    CMTime pts,
    CMTime duration)
{
    DecodeContext *ctx = (DecodeContext *)sourceFrameRefCon;
    if (!ctx) return;

    VideoFrameTiming timing = ctx->timing;
    // Transfer balances the __bridge_retained at submission; ARC releases
    // the decoder when it goes out of scope on every exit path below.
    VideoDecoder *decoder = (__bridge_transfer VideoDecoder *)ctx->decoder;
    free(ctx);

    // Before any early return: a frame that failed still left the decoder, and
    // not counting it would leak backlog upward forever.
    [decoder _frameReturned];

    if (status != noErr || !imageBuffer) {
    static BOOL loggedCB;
    if (!loggedCB) {
      loggedCB = YES;
      FLOG(@"[Decoder] callback: status=%d image=%p", (int)status,
           imageBuffer);
    }
    // A null image with noErr is VT silently dropping a frame - normal. A
    // real error status means the session itself may be malfunctioning -
    // except -12909 (kVTVideoDecoderReferenceMissingErr): deltas right after
    // a reset legitimately miss their reference and the stream self-heals at
    // the next IDR. Rebuilding the session for that only churns (and the
    // rebuild itself resets the reference chain, looping forever).
    if (status != noErr) {
      [decoder _noteCallbackError:status];
    }
    return;
  }
  static BOOL loggedFirstFrame;
  if (!loggedFirstFrame) {
    loggedFirstFrame = YES;
    FLOG(@"[Decoder] first frame decoded OK");
  }

    // Deliver synchronously on the VideoToolbox callback thread:
    // AVSampleBufferDisplayLayer's enqueue is thread-safe, and hopping
    // through the main queue added jitter whenever the main thread was
    // busy with UI or logging.
    id<VideoDecoderDelegate> delegate = decoder.delegate;
    [delegate decoder:decoder
        didDecodePixelBuffer:(CVPixelBufferRef)imageBuffer
                      timing:timing];
}

- (void)reset {
    dispatch_async(_decodeQueue, ^{
        [self _resetOnQueue];
    });
}

- (void)_resetOnQueue {
    if (_session) {
        VTShimDecompressionSessionInvalidate(_session);
        _session = NULL;
    }
    if (_formatDesc) {
        CFRelease(_formatDesc);
        _formatDesc = NULL;
    }
    _paramSets = nil;
}

- (void)dealloc {
    if (_session) VTShimDecompressionSessionInvalidate(_session);
    if (_formatDesc) CFRelease(_formatDesc);
}

#pragma mark - Subclass responsibilities

- (VideoNALKind)kindOfNAL:(const uint8_t *)bytes length:(NSUInteger)length isSPS:(BOOL *)isSPS {
    [self doesNotRecognizeSelector:_cmd];
    return VideoNALKindIgnored;
}

- (NSUInteger)requiredParameterSetCount {
    [self doesNotRecognizeSelector:_cmd];
    return 0;
}

- (OSStatus)createFormatDescription:(CMVideoFormatDescriptionRef *)out
                         parameters:(const uint8_t *const *)params
                              sizes:(const size_t *)sizes
                              count:(size_t)count {
    [self doesNotRecognizeSelector:_cmd];
    return -1;
}

@end
