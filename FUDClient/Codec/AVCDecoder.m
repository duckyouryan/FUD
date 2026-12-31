#import "AVCDecoder.h"
#import "VTShim.h"

@implementation AVCDecoder

- (VideoCodecType)codec { return VideoCodecTypeAVC; }

- (NSUInteger)requiredParameterSetCount { return 2; }  // SPS + PPS

- (VideoNALKind)kindOfNAL:(const uint8_t *)bytes length:(NSUInteger)length isSPS:(BOOL *)isSPS {
    if (length < 1) return VideoNALKindIgnored;
    uint8_t type = bytes[0] & 0x1F;
    switch (type) {
        case 7:  if (isSPS) *isSPS = YES; return VideoNALKindParameterSet;  // SPS
        case 8:  return VideoNALKindParameterSet;                           // PPS
        case 1:                                                             // non-IDR slice
        case 5:  return VideoNALKindSlice;                                  // IDR slice
        default: return VideoNALKindIgnored;                                // SEI, AUD, ...
    }
}

- (OSStatus)createFormatDescription:(CMVideoFormatDescriptionRef *)out
                         parameters:(const uint8_t *const *)params
                              sizes:(const size_t *)sizes
                              count:(size_t)count {
    return VTShimCreateFormatDescriptionFromH264ParameterSets(
            NULL, count, params, sizes, 4, out);
}

@end
