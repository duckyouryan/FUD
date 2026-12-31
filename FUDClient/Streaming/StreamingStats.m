#import "StreamingStats.h"
#import <QuartzCore/QuartzCore.h>  // CACurrentMediaTime

// Everything shared lives under one lock. The previous version guarded only
// some of the counters, and the ones it left out (the EMAs, the fps counter,
// and the "first packet time of the current frame") were exactly the ones
// written from the VideoToolbox callback thread while the UDP queue was
// updating them for the next frame.
@implementation StreamingStats {
    uint32_t _lastFrameId;
    BOOL _hasReceivedFrame;
    NSUInteger _expectedFrames;

    // Per-window counters: loss is computed over the last ~1s, not
    // cumulatively since connect (one early burst used to keep the reported
    // rate elevated forever, and the server's rate controller kept degrading
    // quality because of it).
    NSUInteger _windowExpected;
    NSUInteger _windowReceived;
    NSUInteger _windowDecoded;
    uint64_t _windowBytes;
    CFTimeInterval _windowStart;
}

static inline double ema(double old, double new) {
    return old == 0 ? new : old * 0.9 + new * 0.1;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _windowStart = CACurrentMediaTime();
    }
    return self;
}

#pragma mark - Ingest (UDP receive queue)

- (void)onPacketReceived:(uint32_t)frameId size:(NSUInteger)size {
    @synchronized(self) {
        _bytesReceived += size;
        _windowBytes += size;

        if (!_hasReceivedFrame) {
            _hasReceivedFrame = YES;
            _lastFrameId = frameId;
            return;
        }

        if (frameId > _lastFrameId) {
            uint32_t gap = frameId - _lastFrameId;
            _expectedFrames += gap;
            _windowExpected += gap;
            _lastFrameId = frameId;
        }
    }
}

- (void)onFrameAssembledWithFirstPacketTime:(CFAbsoluteTime)firstPacketTime {
    double assemblyMs = (CFAbsoluteTimeGetCurrent() - firstPacketTime) * 1000.0;
    @synchronized(self) {
        _framesReceived++;
        _windowReceived++;
        _avgAssemblyMs = ema(_avgAssemblyMs, assemblyMs);
    }
}

#pragma mark - Decode / render (VideoToolbox callback thread)

- (void)onFrameDecodedWithTiming:(VideoFrameTiming)timing {
    // From submission to callback: the queue wait that precedes it belongs to
    // the total, not to the decoder.
    double decodeMs = (CFAbsoluteTimeGetCurrent() - timing.submitted) * 1000.0;
    @synchronized(self) {
        _framesDecoded++;
        _windowDecoded++;
        _avgDecodeMs = ema(_avgDecodeMs, decodeMs);
    }
}

- (void)onFrameRenderedWithTiming:(VideoFrameTiming)timing
                        decodeEnd:(CFAbsoluteTime)decodeEnd {
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    double renderMs = (now - decodeEnd) * 1000.0;
    // Measured against this frame's own first packet, which arrives as a
    // parameter precisely so a newer frame cannot overwrite it mid-flight.
    double totalMs = (now - timing.firstPacket) * 1000.0;
    @synchronized(self) {
        _avgRenderMs = ema(_avgRenderMs, renderMs);
        _avgTotalMs = ema(_avgTotalMs, totalMs);
    }
}

#pragma mark - Window (main thread, once a second)

- (void)tickWithDecoderLoad:(VideoDecoderLoad)load {
    CFTimeInterval now = CACurrentMediaTime();
    @synchronized(self) {
        CFTimeInterval elapsed = now - _windowStart;
        if (elapsed < 0.5) return;  // guard against a double tick
        _windowStart = now;

        _decoderBacklog = load.peakBacklog;
        _decoderBusyPercent = load.busyPercent;

        _fps = (int)(_windowDecoded / elapsed + 0.5);

        // With nothing decoded this second the stage timings describe a frame
        // that is long gone. Leaving the averages up reported "19.3ms decode"
        // next to "0 fps", which is not a measurement of anything.
        if (_windowDecoded == 0) {
            _avgDecodeMs = 0;
            _avgRenderMs = 0;
            _avgTotalMs = 0;
        }
        if (_windowReceived == 0) {
            _avgAssemblyMs = 0;
        }

        if (_windowExpected > 0) {
            double lost = 1.0 - (double)_windowReceived / (double)_windowExpected;
            _packetLossRate = lost > 0 ? lost : 0;
            if (_windowExpected > _windowReceived) {
                _framesDropped += _windowExpected - _windowReceived;
            }
        } else {
            _packetLossRate = 0;
        }

        _throughputBps = (uint32_t)((double)_windowBytes / elapsed);

        _windowExpected = 0;
        _windowReceived = 0;
        _windowDecoded = 0;
        _windowBytes = 0;
    }
}

- (void)reset {
    @synchronized(self) {
        _fps = 0;
        _packetLossRate = 0;
        _framesReceived = 0;
        _framesDecoded = 0;
        _framesDropped = 0;
        _bytesReceived = 0;
        _lastFrameId = 0;
        _hasReceivedFrame = NO;
        _expectedFrames = 0;
        _windowExpected = 0;
        _windowReceived = 0;
        _windowDecoded = 0;
        _windowBytes = 0;
        _windowStart = CACurrentMediaTime();
        _throughputBps = 0;
        _decoderBacklog = 0;
        _decoderBusyPercent = 0;
        _avgAssemblyMs = 0;
        _avgDecodeMs = 0;
        _avgRenderMs = 0;
        _avgTotalMs = 0;
    }
}

- (NSDictionary *)snapshot {
    @synchronized(self) {
        return @{
            @"fps": @(_fps),
            @"lossRate": @(_packetLossRate),
            @"framesReceived": @(_framesReceived),
            @"framesDecoded": @(_framesDecoded),
            @"framesDropped": @(_framesDropped),
            @"bytesReceived": @(_bytesReceived),
            @"avgAssemblyMs": @(_avgAssemblyMs),
            @"avgDecodeMs": @(_avgDecodeMs),
            @"avgRenderMs": @(_avgRenderMs),
            @"avgTotalMs": @(_avgTotalMs)
        };
    }
}

@end
