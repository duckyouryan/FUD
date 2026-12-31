#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <CoreVideo/CoreVideo.h>

@interface FrameRenderer : NSObject

// The view to insert under the rest of the hierarchy. Hosts an
// AVSampleBufferDisplayLayer on iOS 8+; below that (where that class does
// not exist) it is a GLVideoView rendering the same NV12 buffers with
// OpenGL ES.
@property (nonatomic, readonly) UIView *displayView;
@property (nonatomic, readonly) CGSize resolution;
@property (nonatomic, readonly) int currentFPS;

- (void)displayPixelBuffer:(CVPixelBufferRef)pixelBuffer;
- (void)flush;
- (void)reset;
/// After an app suspension the display layer's render-server side cannot be
/// trusted (it can sit in a non-Failed status showing black forever), so the
/// layer is recreated unconditionally on resume.
- (void)noteResumeFromSuspend;

@end
