#import "FragmentAssembler.h"

// Per-frame reassembly state: fragments are memcpy'd straight into a
// single preallocated buffer at idx * payloadSize. The old implementation
// allocated an NSNumber key + an NSData payload copy per packet and then
// joined them per frame - thousands of small allocations per second at
// 60 fps, noticeable on A7-class CPUs.
@interface XXFrameBuf : NSObject {
@public
  NSMutableData *data;      // total * payloadSize bytes once payloadSize known
  NSMutableData *seen;      // 1 byte per fragment (0/1)
  NSData *pendingLast;      // last fragment received before payloadSize known
  uint16_t total;
  uint16_t received;
  uint16_t payloadSize;     // size of non-final fragments; 0 = not known yet
  NSUInteger lastLen;
  BOOL haveLast;
  CFAbsoluteTime firstPacketTime;
}
@end
@implementation XXFrameBuf
@end

@implementation FragmentAssembler {
    NSMutableDictionary<NSNumber *, XXFrameBuf *> *_frames;
    uint32_t _lastCompletedFrameId;
    BOOL _hasCompleted;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _frames = [NSMutableDictionary new];
    }
    return self;
}

- (void)_storeFragment:(XXFrameBuf *)fb idx:(uint16_t)idx bytes:(const uint8_t *)bytes length:(NSUInteger)len {
    if (fb->seen.mutableBytes == NULL) return;
    uint8_t *seen = fb->seen.mutableBytes;
    if (seen[idx]) return;  // duplicate packet
    if (!fb->data) {
        fb->data = [NSMutableData dataWithLength:(NSUInteger)fb->total * fb->payloadSize];
    }
    NSUInteger off = (NSUInteger)idx * fb->payloadSize;
    NSUInteger copyLen = MIN(len, fb->data.length - off);
    memcpy((uint8_t *)fb->data.mutableBytes + off, bytes, copyLen);
    seen[idx] = 1;
    fb->received++;
}

- (NSData *)addPacket:(NSData *)packet frameId:(uint32_t *)outFrameId firstPacketTime:(CFAbsoluteTime *)outFirstPacketTime {
    if (packet.length < 8) return nil;

    const uint8_t *bytes = packet.bytes;
    uint32_t frameId = CFSwapInt32BigToHost(*(uint32_t *)(bytes + 0));
    uint16_t fragIdx = CFSwapInt16BigToHost(*(uint16_t *)(bytes + 4));
    uint16_t fragTotal = CFSwapInt16BigToHost(*(uint16_t *)(bytes + 6));

    if (outFrameId) *outFrameId = frameId;
    if (fragTotal == 0 || fragIdx >= fragTotal) return nil;

    if (_hasCompleted && frameId <= _lastCompletedFrameId) {
        // A frameId far below the last completed one isn't a stale
        // duplicate - the server's counter restarted from ~0 (server
        // relaunch / pipeline recreation).
        if (_lastCompletedFrameId - frameId > 10000) {
            [self reset];
        } else {
            return nil;
        }
    }

    NSNumber *key = @(frameId);
    XXFrameBuf *fb = _frames[key];
    if (!fb) {
        fb = [XXFrameBuf new];
        fb->total = fragTotal;
        fb->seen = [NSMutableData dataWithLength:fragTotal];
        fb->firstPacketTime = CFAbsoluteTimeGetCurrent();
        _frames[key] = fb;

        // A new frame started: drop stale incomplete older frames. Each one
        // discarded here is a picture the decoder will never see.
        NSArray *keys = [_frames.allKeys copy];
        for (NSNumber *k in keys) {
            if (k.unsignedIntValue < frameId) {
                [_frames removeObjectForKey:k];
                _droppedFrames++;
            }
        }
    }
    if (fragTotal != fb->total) return nil;  // corrupt/mismatched packet

    const uint8_t *payload = bytes + 8;
    NSUInteger plen = packet.length - 8;

    if (fragIdx == fb->total - 1) {
        // Final fragment: defines the frame's tail length. If we don't yet
        // know the uniform payload size (out-of-order arrival), stash it.
        if (!fb->haveLast) {
            fb->haveLast = YES;
            fb->lastLen = plen;
        }
        if (fb->total == 1) {
            // Single-fragment frame - complete right away.
            _lastCompletedFrameId = frameId;
            _hasCompleted = YES;
            if (outFirstPacketTime) *outFirstPacketTime = fb->firstPacketTime;
            NSData *frame = [NSData dataWithBytes:payload length:plen];
            [_frames removeObjectForKey:key];
            return frame;
        }
        if (fb->payloadSize == 0) {
            if (!fb->pendingLast) fb->pendingLast = [NSData dataWithBytes:payload length:plen];
        } else {
            [self _storeFragment:fb idx:fragIdx bytes:payload length:plen];
        }
    } else {
        if (fb->payloadSize == 0) {
            fb->payloadSize = (uint16_t)plen;
            if (fb->pendingLast) {
                [self _storeFragment:fb idx:fb->total - 1 bytes:fb->pendingLast.bytes length:fb->pendingLast.length];
                fb->pendingLast = nil;
            }
        }
        [self _storeFragment:fb idx:fragIdx bytes:payload length:plen];
    }

    if (fb->received < fb->total) return nil;

    // Complete: trim the buffer to the real frame length.
    NSUInteger frameLen = (NSUInteger)(fb->total - 1) * fb->payloadSize + fb->lastLen;
    [fb->data setLength:frameLen];
    NSData *frame = fb->data;
    [_frames removeObjectForKey:key];
    _lastCompletedFrameId = frameId;
    _hasCompleted = YES;
    if (outFirstPacketTime) *outFirstPacketTime = fb->firstPacketTime;
    return frame;
}

- (void)reset {
    [_frames removeAllObjects];
    _droppedFrames = 0;
    _hasCompleted = NO;
    _lastCompletedFrameId = 0;
}

@end
