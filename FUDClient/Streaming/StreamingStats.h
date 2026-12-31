#import <Foundation/Foundation.h>
#import "VideoDecoder.h"  // VideoFrameTiming

/// Per-second telemetry sent to the server, which drives its rate controller.
///
/// Three threads reach in here: the UDP receive queue (packets, reassembly),
/// the VideoToolbox callback thread (decode, render) and main (the once-a-second
/// report). Every counter is therefore behind the same lock, and no measurement
/// is stored half-finished in an ivar for another thread to pick up - see
/// VideoFrameTiming for why.
@interface StreamingStats : NSObject

@property (nonatomic, readonly) int fps;
/// Share of frames that never assembled, over the last window. NOT packet
/// loss: one lost fragment kills its whole frame, so this reads far higher
/// than the link's actual drop rate, and it also counts frames lost because
/// this device was too slow to drain its socket.
@property (nonatomic, readonly) double packetLossRate;
@property (nonatomic, readonly) NSUInteger framesReceived;
@property (nonatomic, readonly) NSUInteger framesDecoded;
@property (nonatomic, readonly) NSUInteger framesDropped;
@property (nonatomic, readonly) uint64_t bytesReceived;

/// Spread of one frame's fragments: first packet -> frame complete.
@property (nonatomic, readonly) double avgAssemblyMs;
/// VideoToolbox submit -> callback. Excludes the wait on the decode queue.
@property (nonatomic, readonly) double avgDecodeMs;
/// Cost of handing the picture to the display layer (an enqueue, not a draw).
@property (nonatomic, readonly) double avgRenderMs;
/// First packet of a frame -> that same frame enqueued for display.
@property (nonatomic, readonly) double avgTotalMs;
/// Deepest the decoder's queue got during the last window, and how much of
/// that window it had work. Together these say whether the device is keeping
/// up - see VideoDecoderLoad.
@property (nonatomic, readonly) uint8_t decoderBacklog;
@property (nonatomic, readonly) uint8_t decoderBusyPercent;

/// Actually delivered payload rate over the last window. The server needs
/// this to tell "the link is saturated" from "the screen was just static".
@property (nonatomic, readonly) uint32_t throughputBps;

- (void)onPacketReceived:(uint32_t)frameId size:(NSUInteger)size;
- (void)onFrameAssembledWithFirstPacketTime:(CFAbsoluteTime)firstPacketTime;
- (void)onFrameDecodedWithTiming:(VideoFrameTiming)timing;
/// `decodeEnd` is when the decoded frame arrived, i.e. when rendering started.
- (void)onFrameRenderedWithTiming:(VideoFrameTiming)timing
                        decodeEnd:(CFAbsoluteTime)decodeEnd;

/// Closes the current window and recomputes fps, loss and throughput. Must be
/// called once a second; these used to be recomputed inside the decode
/// callback, so when frames stopped arriving they froze at their last values
/// instead of falling to zero - and a frozen throughput is exactly what makes
/// the server's rate controller think there is room to climb.
- (void)tickWithDecoderLoad:(VideoDecoderLoad)load;

- (void)reset;
- (NSDictionary *)snapshot;

@end
