#import "VideoDecoder.h"

/// H.265 / HEVC (Annex-B). The NAL header is two bytes and the type lives in
/// bits 1-6 of the first, so it needs a different mask and shift from AVC.
/// Types 0-31 are coded slices (IRAP/IDR included), 32/33/34 are VPS/SPS/PPS.
@interface HEVCDecoder : VideoDecoder
@end
