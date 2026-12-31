#import <CoreVideo/CoreVideo.h>
#import <UIKit/UIKit.h>

// OpenGL ES 2 renderer for decoded NV12 pixel buffers. Used on iOS < 8,
// where AVSampleBufferDisplayLayer does not exist. Two textures per frame
// (Y plane + interleaved CbCr plane) via CVOpenGLESTextureCache, converted
// to RGB (BT.601 video range) in the fragment shader.
//
// displayPixelBuffer: is called from the VideoToolbox callback thread; all
// GL state is serialized on an internal lock.
@interface GLVideoView : UIView

- (void)displayPixelBuffer:(CVPixelBufferRef)pixelBuffer;
- (void)clear;

@end
