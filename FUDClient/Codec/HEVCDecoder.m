#import "HEVCDecoder.h"
#import "FileLogger.h"
#import <VideoToolbox/VideoToolbox.h>

@implementation HEVCDecoder

- (VideoCodecType)codec { return VideoCodecTypeHEVC; }

- (NSUInteger)requiredParameterSetCount { return 3; }  // VPS + SPS + PPS

- (VideoNALKind)kindOfNAL:(const uint8_t *)bytes length:(NSUInteger)length isSPS:(BOOL *)isSPS {
    if (length < 2) return VideoNALKindIgnored;  // two-byte header
    uint8_t type = (bytes[0] >> 1) & 0x3F;
    switch (type) {
        case 32: return VideoNALKindParameterSet;                           // VPS
        case 33: if (isSPS) *isSPS = YES; return VideoNALKindParameterSet;  // SPS
        case 34: return VideoNALKindParameterSet;                           // PPS
        default:
            // 0-31 are VCL (slice) types; 35+ are AUD, SEI, filler and such.
            return type <= 31 ? VideoNALKindSlice : VideoNALKindIgnored;
    }
}

- (OSStatus)createFormatDescription:(CMVideoFormatDescriptionRef *)out
                         parameters:(const uint8_t *const *)params
                              sizes:(const size_t *)sizes
                              count:(size_t)count {
    // The deployment target is iOS 8 but this API is iOS 11+, so it is weakly
    // linked and the symbol is NULL on older systems. @available cannot be
    // used: it lowers to __availability_version_check, which does not exist in
    // the iOS 8 runtime and fails to link. Note the & - without it the name
    // decays to a function pointer the compiler treats as never-null, and the
    // guard silently does nothing.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wunguarded-availability-new"
    if (&CMVideoFormatDescriptionCreateFromHEVCParameterSets == NULL) {
        FLOG(@"[Decoder] HEVC stream but this OS is too old to decode it "
             @"(needs iOS 11+) - switch the server to AVC");
        return -1;
    }
    return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
        NULL, count, params, sizes, 4, NULL, out);
#pragma clang diagnostic pop
}

@end
