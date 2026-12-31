#import "FrameRenderer.h"
#import "GLVideoView.h"
#import "FileLogger.h"
#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <QuartzCore/QuartzCore.h>

// On iOS, CALayer has no autoresizingMask (that's macOS-only), so the sample
// layer is sized from layoutSubviews of this minimal host view.
@interface FUDSampleLayerHostView : UIView
@end

@implementation FUDSampleLayerHostView
- (void)layoutSubviews {
  [super layoutSubviews];
  for (CALayer *sublayer in self.layer.sublayers)
    sublayer.frame = self.bounds;
}
@end

@implementation FrameRenderer {
  UIView *_container;
  // Exactly one of these is non-nil, chosen once at init by what the OS has.
  AVSampleBufferDisplayLayer *_displayLayer;   // iOS 8+
  GLVideoView *_glView;                        // iOS < 8
  CFTimeInterval _lastRecreation;
  NSMutableArray *_retiredLayers;

  int64_t _frameCount;
  int _fpsCounter;
  CFTimeInterval _lastFPSUpdate;
}

- (instancetype)init {
  self = [super init];
  if (self) {
    // iOS 6/7 ship a private, incomplete AVSampleBufferDisplayLayer in
    // AVFoundation - the class exists but lacks -status/-enqueueSampleBuffer:,
    // so the class check alone picks a path that crashes on first frame.
    Class displayLayerClass = NSClassFromString(@"AVSampleBufferDisplayLayer");
    BOOL usable = displayLayerClass &&
        [displayLayerClass instancesRespondToSelector:@selector(status)] &&
        [displayLayerClass
            instancesRespondToSelector:@selector(enqueueSampleBuffer:)];
    if (usable) {
      _retiredLayers = [[NSMutableArray alloc] init];
      _container = [[FUDSampleLayerHostView alloc] init];
      _container.backgroundColor = [UIColor blackColor];
      _displayLayer = [[AVSampleBufferDisplayLayer alloc] init];
      _displayLayer.videoGravity = AVLayerVideoGravityResizeAspect;
      _displayLayer.backgroundColor = [UIColor blackColor].CGColor;
      [_container.layer addSublayer:_displayLayer];
    } else {
      _glView = [[GLVideoView alloc] init];
      _glView.backgroundColor = [UIColor blackColor];
      _container = _glView;
    }
  }
  return self;
}

- (UIView *)displayView {
  return _container;
}

// iOS 8+ interrupts the display layer and it never recovers on its own.
// Recreate it, at most once every 2 seconds. Never remove the failed layer
// right away: its render thread (MediaToolbox) may still reference it. Hide
// it, keep it in _retiredLayers (capped), and remove the oldest one later,
// long after its render thread has moved on. (Learned in FUDClient_v2.)
- (void)_recreateLayer {
  if (!_displayLayer) return;
  _displayLayer.hidden = YES;
  [_retiredLayers addObject:_displayLayer];
  if (_retiredLayers.count > 2) {
    CALayer *oldest = [_retiredLayers objectAtIndex:0];
    [_retiredLayers removeObjectAtIndex:0];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [oldest removeFromSuperlayer];
    });
  }
  _displayLayer = [[AVSampleBufferDisplayLayer alloc] init];
  _displayLayer.videoGravity = AVLayerVideoGravityResizeAspect;
  _displayLayer.backgroundColor = [UIColor blackColor].CGColor;
  _displayLayer.frame = _container.bounds;
  [_container.layer addSublayer:_displayLayer];
}

// After suspension the render-server side of the display layer cannot be
// trusted: the layer may sit in a non-Failed status and still show black
// forever, which the failure-driven recreation below never triggers. Called
// on resume; cheap insurance next to the per-frame status check.
- (void)noteResumeFromSuspend {
  if (!_displayLayer) return;
  dispatch_async(dispatch_get_main_queue(), ^{
    [self _recreateLayer];
  });
}

- (void)displayPixelBuffer:(CVPixelBufferRef)pixelBuffer {
  if (!pixelBuffer) return;

  if (_glView) {
    size_t width = CVPixelBufferGetWidth(pixelBuffer);
    size_t height = CVPixelBufferGetHeight(pixelBuffer);
    _resolution = CGSizeMake(width, height);
    [_glView displayPixelBuffer:pixelBuffer];
    [self _updateFPS];
    _frameCount++;
    return;
  }

  // Update resolution
  size_t width = CVPixelBufferGetWidth(pixelBuffer);
  size_t height = CVPixelBufferGetHeight(pixelBuffer);
  _resolution = CGSizeMake(width, height);

  // Create format description
  CMVideoFormatDescriptionRef formatDesc = NULL;
  OSStatus status = CMVideoFormatDescriptionCreateForImageBuffer(NULL, pixelBuffer, &formatDesc);
  if (status != noErr || !formatDesc) return;

  // Create sample buffer with monotonically increasing timing.
  // iOS 8's AVSampleBufferDisplayLayer goes to "failed" when every frame
  // has presentationTimeStamp = kCMTimeZero.
  CMSampleTimingInfo timing = {
    .duration = kCMTimeInvalid,
    .presentationTimeStamp = CMTimeMake(_frameCount, 30),
    .decodeTimeStamp = kCMTimeInvalid
  };

  CMSampleBufferRef sampleBuffer = NULL;
  status = CMSampleBufferCreateForImageBuffer(
      kCFAllocatorDefault, pixelBuffer, true, NULL, NULL,
      formatDesc, &timing, &sampleBuffer);

  CFRelease(formatDesc);

  if (status != noErr || !sampleBuffer) return;

  // Set display immediately flag
  CFArrayRef attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, true);
  if (attachments && CFArrayGetCount(attachments) > 0) {
    CFMutableDictionaryRef dict = (CFMutableDictionaryRef)CFArrayGetValueAtIndex(attachments, 0);
    CFDictionarySetValue(dict, kCMSampleAttachmentKey_DisplayImmediately, kCFBooleanTrue);
  }

  // Handle layer failure (iOS 8+): recreate, throttled.
  if (_displayLayer.status == AVQueuedSampleBufferRenderingStatusFailed) {
    CFTimeInterval now = CACurrentMediaTime();
    if (now - _lastRecreation > 2.0) {
      _lastRecreation = now;
      dispatch_async(dispatch_get_main_queue(), ^{
        [self _recreateLayer];
      });
    }
    CFRelease(sampleBuffer);
    return;
  }

  // Enqueue for display
  [_displayLayer enqueueSampleBuffer:sampleBuffer];
  CFRelease(sampleBuffer);

  if (_frameCount % 300 == 0) {
    FLOG(@"[Renderer] enqueued frame %lld, layer status %ld", (long long)_frameCount,
         (long)_displayLayer.status);
  }

  // Update FPS
  [self _updateFPS];

  _frameCount++;
}

- (void)_updateFPS {
  _fpsCounter++;

  CFTimeInterval now = CACurrentMediaTime();
  if (_lastFPSUpdate == 0) {
    _lastFPSUpdate = now;
    return;
  }

  CFTimeInterval elapsed = now - _lastFPSUpdate;
  if (elapsed >= 1.0) {
    _currentFPS = (int)(_fpsCounter / elapsed);
    _fpsCounter = 0;
    _lastFPSUpdate = now;
  }
}

- (void)flush {
  if (_displayLayer) {
    [_displayLayer flush];
  }
  // GL path: deliberately NOT clearing. This is called on every keyframe
  // (and the server emits one every 2s), and presenting black here is what
  // the per-second black flashes were. There is no frame queue to drop on
  // this path - the next presented frame is already the freshest.
}

- (void)reset {
  if (_displayLayer)
    [_displayLayer flush];
  else
    [_glView clear];
  _frameCount = 0;
  _fpsCounter = 0;
  _currentFPS = 0;
  _lastFPSUpdate = 0;
  _resolution = CGSizeZero;
}

@end
