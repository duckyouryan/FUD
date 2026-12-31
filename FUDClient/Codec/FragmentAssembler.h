#import <Foundation/Foundation.h>

@interface FragmentAssembler : NSObject

/// Frames abandoned because a fragment never arrived. A frame needs every one
/// of its fragments, so a single lost UDP packet costs the whole picture - and
/// a keyframe is 70-200 fragments at full resolution, which is why loss shows
/// up as a grey screen until the next one. The session watches this counter to
/// know when to ask the server for a fresh keyframe.
@property(nonatomic, readonly) uint32_t droppedFrames;

- (NSData *)addPacket:(NSData *)packet frameId:(uint32_t *)outFrameId firstPacketTime:(CFAbsoluteTime *)outFirstPacketTime;
- (void)reset;

@end
