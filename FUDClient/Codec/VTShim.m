#import "VTShim.h"
#import "FileLogger.h"
#import <dlfcn.h>

static OSStatus (*_VTDecompressionSessionCreate)(
    CFAllocatorRef, CMVideoFormatDescriptionRef, CFDictionaryRef,
    CFDictionaryRef, const void *, void *);
static void (*_VTDecompressionSessionInvalidate)(void *);
static OSStatus (*_VTDecompressionSessionDecodeFrame)(
    void *, CMSampleBufferRef, uint32_t, void *, uint32_t *);
static OSStatus (*_CMVideoFormatDescriptionCreateFromH264ParameterSets)(
    CFAllocatorRef, size_t, const uint8_t *const *, const size_t *, int,
    CMFormatDescriptionRef *);

static void VTShimLoad(void) {
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    // iOS 8+: the app links VideoToolbox (weakly), so the symbols are already
    // in the global namespace. Below 8 the weak link binds to NULL: on iOS
    // 5/6 the framework ships only inside the dyld shared cache (its on-disk
    // file is a 0-byte placeholder), which satisfies dlopen but not a weak
    // import at launch.
    _VTDecompressionSessionCreate =
        dlsym(RTLD_DEFAULT, "VTDecompressionSessionCreate");
    if (!_VTDecompressionSessionCreate) {
      static const char *kPaths[] = {
        "/System/Library/Frameworks/VideoToolbox.framework/VideoToolbox",
        "/System/Library/PrivateFrameworks/VideoToolbox.framework/VideoToolbox",
      };
      void *vt = NULL;
      for (size_t i = 0; i < sizeof(kPaths) / sizeof(kPaths[0]) && !vt; i++) {
        vt = dlopen(kPaths[i], RTLD_NOW | RTLD_LOCAL);
        FLOG(@"[VTShim] dlopen %s -> %s%p", kPaths[i],
              vt ? "" : dlerror(), vt);
      }
      if (vt) {
        _VTDecompressionSessionCreate =
            dlsym(vt, "VTDecompressionSessionCreate");
        _VTDecompressionSessionInvalidate =
            dlsym(vt, "VTDecompressionSessionInvalidate");
        _VTDecompressionSessionDecodeFrame =
            dlsym(vt, "VTDecompressionSessionDecodeFrame");
      }
      FLOG(@"[VTShim] private VT: create=%p invalidate=%p decode=%p",
            _VTDecompressionSessionCreate, _VTDecompressionSessionInvalidate,
            _VTDecompressionSessionDecodeFrame);
    } else {
      _VTDecompressionSessionInvalidate =
          dlsym(RTLD_DEFAULT, "VTDecompressionSessionInvalidate");
      _VTDecompressionSessionDecodeFrame =
          dlsym(RTLD_DEFAULT, "VTDecompressionSessionDecodeFrame");
      FLOG(@"[VTShim] linked VT: create=%p invalidate=%p decode=%p",
           _VTDecompressionSessionCreate, _VTDecompressionSessionInvalidate,
           _VTDecompressionSessionDecodeFrame);
    }

    // CoreMedia.framework is linked on every supported iOS; the H264 format
    // description constructor is exported there even before it became public.
    _CMVideoFormatDescriptionCreateFromH264ParameterSets =
        dlsym(RTLD_DEFAULT,
              "CMVideoFormatDescriptionCreateFromH264ParameterSets");
    FLOG(@"[VTShim] H264 format desc ctor=%p",
          _CMVideoFormatDescriptionCreateFromH264ParameterSets);
  });
}

BOOL VTShimAvailable(void) {
  VTShimLoad();
  // The H264 format description has a fallback (avcC + plain
  // CMVideoFormatDescriptionCreate, see below), so only the session trio
  // gates availability.
  return _VTDecompressionSessionCreate &&
         _VTDecompressionSessionInvalidate &&
         _VTDecompressionSessionDecodeFrame;
}

OSStatus VTShimDecompressionSessionCreate(
    CFAllocatorRef allocator, CMVideoFormatDescriptionRef videoFormatDescription,
    CFDictionaryRef videoDecoderSpecification,
    CFDictionaryRef destinationImageBufferAttributes,
    const void *outputCallback, void *decompressionSessionOut) {
  VTShimLoad();
  if (!_VTDecompressionSessionCreate) return -1;
  return _VTDecompressionSessionCreate(
      allocator, videoFormatDescription, videoDecoderSpecification,
      destinationImageBufferAttributes, outputCallback,
      decompressionSessionOut);
}

void VTShimDecompressionSessionInvalidate(void *session) {
  if (_VTDecompressionSessionInvalidate)
    _VTDecompressionSessionInvalidate(session);
}

OSStatus VTShimDecompressionSessionDecodeFrame(
    void *session, CMSampleBufferRef sampleBuffer, uint32_t decodeFlags,
    void *sourceFrameRefCon, uint32_t *infoFlagsOut) {
  if (!_VTDecompressionSessionDecodeFrame) return -1;
  return _VTDecompressionSessionDecodeFrame(session, sampleBuffer, decodeFlags,
                                            sourceFrameRefCon, infoFlagsOut);
}

// Minimal Exp-Golomb reader for the SPS parse below.
typedef struct {
  const uint8_t *data;
  size_t size;
  size_t bit;
} VTBitReader;

static uint32_t VTBits(VTBitReader *r, int n) {
  uint32_t v = 0;
  for (int i = 0; i < n && r->bit / 8 < r->size; i++) {
    v = (v << 1) | ((r->data[r->bit / 8] >> (7 - (r->bit % 8))) & 1);
    r->bit++;
  }
  return v;
}

static uint32_t VTUE(VTBitReader *r) {
  int zeros = 0;
  while (VTBits(r, 1) == 0 && zeros < 32) zeros++;
  return (1u << zeros) - 1 + VTBits(r, zeros);
}

// Width/height out of a raw SPS NAL (with emulation prevention bytes).
// CMVideoFormatDescriptionCreate needs real dimensions: a 0x0 description
// makes the iOS 6 VideoToolbox session accept frames and then never produce
// a single callback.
static void VTParseSPSDimensions(const uint8_t *nal, size_t len,
                                 int *outW, int *outH) {
  *outW = 0;
  *outH = 0;
  if (len < 5) return;

  // Strip 00 00 03 emulation prevention.
  uint8_t buf[256];
  size_t n = 0;
  for (size_t i = 1; i < len && n < sizeof(buf); i++) {  // skip NAL header
    if (i + 1 < len && nal[i] == 0 && nal[i + 1] == 0 &&
        nal[i + 2] == 3) {
      i += 2;
      continue;
    }
    buf[n++] = nal[i];
  }
  if (n < 4) return;

  VTBitReader r = {buf, n, 0};
  int profile = VTBits(&r, 8);
  VTBits(&r, 8);  // constraint flags
  VTBits(&r, 8);  // level_idc
  VTUE(&r);       // seq_parameter_set_id

  if (profile == 100 || profile == 110 || profile == 122 || profile == 244 ||
      profile == 44 || profile == 83 || profile == 86 || profile == 118 ||
      profile == 128 || profile == 138 || profile == 139 || profile == 134) {
    uint32_t chroma = VTUE(&r);  // chroma_format_idc
    if (chroma == 3) VTBits(&r, 1);
    VTUE(&r);  // bit_depth_luma_minus8
    VTUE(&r);  // bit_depth_chroma_minus8
    VTBits(&r, 1);
    if (VTBits(&r, 1)) {  // seq_scaling_matrix_present
      int count = chroma != 3 ? 8 : 12;
      for (int i = 0; i < count; i++) {
        if (VTBits(&r, 1)) {  // scaling list present
          int size = i < 6 ? 16 : 64;
          int last = 8, next = 8;
          for (int j = 0; j < size && next; j++) {
            // se(v): k=0->0, odd k -> +(k+1)/2, even k -> -k/2
            uint32_t k = VTUE(&r);
            int se = (k % 2 == 0) ? -(int)(k / 2) : (int)((k + 1) / 2);
            next = (last + se + 256) % 256;
            last = next ? next : last;
          }
        }
      }
    }
  }

  VTUE(&r);  // log2_max_frame_num_minus4
  uint32_t poc = VTUE(&r);
  if (poc == 0) {
    VTUE(&r);
  } else if (poc == 1) {
    VTBits(&r, 1);
    VTUE(&r);
    VTUE(&r);
    uint32_t cycles = VTUE(&r);
    for (uint32_t i = 0; i < cycles; i++) VTUE(&r);
  }
  VTUE(&r);       // max_num_ref_frames
  VTBits(&r, 1);  // gaps_in_frame_num
  uint32_t wMbs = VTUE(&r) + 1;
  uint32_t hMapUnits = VTUE(&r) + 1;
  uint32_t frameOnly = VTBits(&r, 1);
  if (!frameOnly) VTBits(&r, 1);  // mb_adaptive_frame_field
  VTBits(&r, 1);                  // direct_8x8_inference
  int cropX = 0, cropY = 0;
  if (VTBits(&r, 1)) {            // frame_cropping
    cropX = (int)(VTUE(&r) + VTUE(&r));   // left + right
    cropY = (int)(VTUE(&r) + VTUE(&r));   // top + bottom
  }
  // 4:2:0: crop unit is 2 luma samples horizontally, 2*frameMbs vertically.
  int w = (int)(wMbs * 16) - cropX * 2;
  int h = (int)(hMapUnits * 16 * (frameOnly ? 1 : 2)) - cropY * (frameOnly ? 2 : 4);
  if (w > 0 && h > 0) {
    *outW = w;
    *outH = h;
  }
}

// Pre-iOS 8 fallback when CoreMedia does not export
// CMVideoFormatDescriptionCreateFromH264ParameterSets: pack SPS/PPS into an
// avcC atom and let plain CMVideoFormatDescriptionCreate (iOS 4+) parse it.
static OSStatus VTShimCreateFormatDescriptionViaAvcC(
    CFAllocatorRef allocator, size_t parameterSetCount,
    const uint8_t *const *parameterSetPointers,
    const size_t *parameterSetSizes, int NALUnitHeaderLength,
    CMFormatDescriptionRef *formatDescriptionOut) {
  if (parameterSetCount < 2) return -1;

  const uint8_t *sps = parameterSetPointers[0];
  size_t spsSize = parameterSetSizes[0];
  if (spsSize < 4) return -1;

  NSMutableData *avcC = [NSMutableData data];
  uint8_t header[6] = {
    1,          // configurationVersion
    sps[1],     // AVCProfileIndication
    sps[2],     // profile_compatibility
    sps[3],     // AVCLevelIndication
    (uint8_t)(0xFC | (NALUnitHeaderLength - 1)),
    (uint8_t)(0xE0 | 1),  // one SPS follows
  };
  [avcC appendBytes:header length:sizeof(header)];
  uint16_t len = CFSwapInt16HostToBig((uint16_t)spsSize);
  [avcC appendBytes:&len length:2];
  [avcC appendBytes:sps length:spsSize];

  uint8_t numPPS = (uint8_t)(parameterSetCount - 1);
  [avcC appendBytes:&numPPS length:1];
  for (size_t i = 1; i < parameterSetCount; i++) {
    uint16_t plen = CFSwapInt16HostToBig((uint16_t)parameterSetSizes[i]);
    [avcC appendBytes:&plen length:2];
    [avcC appendBytes:parameterSetPointers[i] length:parameterSetSizes[i]];
  }

  // The extension key's string value is what CoreMedia compares against, so
  // a literal works even where the exported constant is absent.
  NSDictionary *atoms = @{ @"avcC" : avcC };
  NSDictionary *extensions = @{
    (id)CFSTR("SampleDescriptionExtensionAtoms") : atoms
  };

  int w = 0, h = 0;
  VTParseSPSDimensions(sps, spsSize, &w, &h);
  OSStatus ret = CMVideoFormatDescriptionCreate(
      allocator, kCMVideoCodecType_H264, w, h,
      (__bridge CFDictionaryRef)extensions, formatDescriptionOut);
  FLOG(@"[VTShim] avcC fallback format desc: %d (%dx%d)", (int)ret, w, h);
  return ret;
}

OSStatus VTShimCreateFormatDescriptionFromH264ParameterSets(
    CFAllocatorRef allocator, size_t parameterSetCount,
    const uint8_t *const *parameterSetPointers,
    const size_t *parameterSetSizes, int NALUnitHeaderLength,
    CMFormatDescriptionRef *formatDescriptionOut) {
  VTShimLoad();
  if (_CMVideoFormatDescriptionCreateFromH264ParameterSets) {
    return _CMVideoFormatDescriptionCreateFromH264ParameterSets(
        allocator, parameterSetCount, parameterSetPointers, parameterSetSizes,
        NALUnitHeaderLength, formatDescriptionOut);
  }
  return VTShimCreateFormatDescriptionViaAvcC(
      allocator, parameterSetCount, parameterSetPointers, parameterSetSizes,
      NALUnitHeaderLength, formatDescriptionOut);
}
