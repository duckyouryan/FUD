#import "VideoDecoder.h"

/// AVC / H.264 (Annex-B). NAL header is one byte, type in the low 5 bits;
/// SPS = 7, PPS = 8, coded slices are 1 (non-IDR) and 5 (IDR).
@interface AVCDecoder : VideoDecoder
@end
