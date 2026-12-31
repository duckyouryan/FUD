#import <Foundation/Foundation.h>

@interface AirPlayAudioPlayer : NSObject

@property (nonatomic) float volume;

- (void)enqueueAACData:(NSData *)data rtpTime:(uint32_t)rtpTime;
- (void)flush;
- (void)stop;

@end
