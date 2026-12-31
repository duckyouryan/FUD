#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>

// VideoToolbox became a public framework in iOS 8, but the same framework
// (and the same C API) has existed privately since iOS 4.x at
// /System/Library/PrivateFrameworks. The .deb build targets iOS 5.1, where
// the public path does not exist, so every VTDecompressionSession* call goes
// through these pointers: resolved from the linked framework on iOS 8+
// (RTLD_DEFAULT) or dlopen'ed from PrivateFrameworks below that.
//
// CMVideoFormatDescriptionCreateFromH264ParameterSets is public since iOS 8
// but exported by CoreMedia on every iOS this build runs on, so it is
// resolved the same way.

BOOL VTShimAvailable(void);

OSStatus VTShimDecompressionSessionCreate(
    CFAllocatorRef allocator,
    CMVideoFormatDescriptionRef videoFormatDescription,
    CFDictionaryRef videoDecoderSpecification,
    CFDictionaryRef destinationImageBufferAttributes,
    const void *outputCallback,  // VTDecompressionOutputCallbackRecord *
    void *decompressionSessionOut);

void VTShimDecompressionSessionInvalidate(void *session);

OSStatus VTShimDecompressionSessionDecodeFrame(
    void *session,
    CMSampleBufferRef sampleBuffer,
    uint32_t decodeFlags,  // VTDecodeFrameFlags
    void *sourceFrameRefCon,
    uint32_t *infoFlagsOut);  // VTDecodeInfoFlags *

OSStatus VTShimCreateFormatDescriptionFromH264ParameterSets(
    CFAllocatorRef allocator,
    size_t parameterSetCount,
    const uint8_t *const *parameterSetPointers,
    const size_t *parameterSetSizes,
    int NALUnitHeaderLength,
    CMFormatDescriptionRef *formatDescriptionOut);
