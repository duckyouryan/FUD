#import <CoreMedia/CoreMedia.h>  // CMVideoFormatDescriptionRef, OSStatus
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>

@class VideoDecoder;

/// Which codec the incoming Annex-B stream carries. Chosen by the server per
/// device and announced in the CONFIG line.
typedef NS_ENUM(NSInteger, VideoCodecType) {
  VideoCodecTypeAVC,
  VideoCodecTypeHEVC
};

/// How hard the decoder is working, measured over the window since the last
/// snapshot. This is the pair of numbers that actually answers "is this device
/// keeping up", which neither the frame rate nor the per-frame latency can:
/// the frame rate only says how much was sent, and latency is the depth of the
/// pipeline, not its capacity.
typedef struct {
  uint8_t peakBacklog;   ///< most frames waiting inside VideoToolbox at once
  uint8_t busyPercent;   ///< share of the window with at least one frame in flight
} VideoDecoderLoad;

/// Timestamps that travel with one frame, so every stage can be measured
/// without any of them living in a shared field. They used to: the stats
/// object kept "the first packet time of the current frame" in an ivar, which
/// the reassembly thread overwrote with the next frame while the decode
/// callback thread was still using it for the previous one.
typedef struct {
  CFAbsoluteTime firstPacket;  ///< first fragment of this frame arrived
  CFAbsoluteTime submitted;    ///< handed to VideoToolbox (after queue wait)
} VideoFrameTiming;

@protocol VideoDecoderDelegate <NSObject>
- (void)decoder:(VideoDecoder *)decoder
    didDecodePixelBuffer:(CVPixelBufferRef)pixelBuffer
                  timing:(VideoFrameTiming)timing;
- (void)decoder:(VideoDecoder *)decoder didChangeResolution:(CGSize)size;
- (void)decoderDidReceiveKeyframe:(VideoDecoder *)decoder;
/// The input queue outran the decoder; the decoder is dropping everything
/// until the next IDR and needs the server to emit one.
- (void)decoderNeedsKeyframe:(VideoDecoder *)decoder;
@end

/// Abstract base: owns everything that is identical for AVC and HEVC - the
/// VideoToolbox session, Annex-B start-code scanning, NV12 output, submitting
/// length-prefixed sample buffers, and teardown.
///
/// Subclasses supply only the two things that actually differ between the
/// codecs: how a NAL unit is classified, and how a format description is built
/// from the collected parameter sets. Use +decoderForCodec: rather than
/// instantiating this directly.
@interface VideoDecoder : NSObject

@property(nonatomic, weak) id<VideoDecoderDelegate> delegate;
@property(nonatomic, readonly) dispatch_queue_t decodeQueue;
/// Codec this instance handles. Constant for its lifetime - switching codecs
/// means building a new decoder (see +decoderForCodec:).
@property(nonatomic, readonly) VideoCodecType codec;

+ (instancetype)decoderForCodec:(VideoCodecType)codec;

/// The assembled frame straight from FragmentAssembler: 4-byte big-endian
/// wire length, then Annex-B. The prefix is skipped by the decoder itself -
/// passing the buffer whole avoids a per-frame copy. Feeders without the
/// wire prefix (the AirPlay path in FUDClient_v2) leave
/// `wirePrefixLength` at 0 and hand over plain Annex-B.
/// `firstPacketTime` is when this frame's first fragment arrived; it is carried
/// through to the delegate untouched so end-to-end latency can be measured
/// against the right frame.
- (void)decodeFrameData:(NSData *)frameData
        firstPacketTime:(CFAbsoluteTime)firstPacketTime;

/// Bytes of wire framing before the Annex-B stream (4 for the FUD protocol,
/// 0 for AirPlay). Set once before the first frame.
@property(nonatomic, assign) NSUInteger wirePrefixLength;
@property(nonatomic, assign) BOOL dropsOnOverload;
- (void)reset;

/// Load since the previous call, and starts a new window. Called once a second
/// from the stats report.
- (VideoDecoderLoad)takeLoadSnapshot;

@end

/// What a subclass reports about one NAL unit.
typedef NS_ENUM(NSInteger, VideoNALKind) {
  VideoNALKindIgnored,     ///< SEI, filler, delimiters - nothing to do
  VideoNALKindParameterSet,///< VPS / SPS / PPS: feeds the format description
  VideoNALKindSlice        ///< coded picture data: gets submitted to the decoder
};

/// Implemented by AVCDecoder / HEVCDecoder. Not for callers.
@interface VideoDecoder (Subclass)

/// Classify one NAL unit (payload only, start code already stripped).
/// `isSPS` marks the sequence parameter set, whose arrival is what the base
/// class treats as a keyframe.
- (VideoNALKind)kindOfNAL:(const uint8_t *)bytes length:(NSUInteger)length isSPS:(BOOL *)isSPS;

/// How many parameter sets are needed before a format description can be built
/// (2 for AVC's SPS+PPS, 3 for HEVC's VPS+SPS+PPS).
- (NSUInteger)requiredParameterSetCount;

/// Build a format description from `count` parameter sets, in stream order.
/// Returns noErr on success; the base class logs and gives up otherwise.
- (OSStatus)createFormatDescription:(CMVideoFormatDescriptionRef *)out
                         parameters:(const uint8_t *const *)params
                              sizes:(const size_t *)sizes
                              count:(size_t)count;

@end
