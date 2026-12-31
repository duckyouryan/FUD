#import <Foundation/Foundation.h>

@protocol AirPlayServerDelegate;

typedef NS_ENUM(NSInteger, AirPlayServerState) {
    AirPlayServerStateStopped,
    AirPlayServerStateStarting,
    AirPlayServerStateRunning,
    AirPlayServerStateError
};

@interface AirPlayServer : NSObject

@property (nonatomic, weak) id<AirPlayServerDelegate> delegate;
@property (nonatomic, readonly) AirPlayServerState state;
@property (nonatomic, readonly) uint16_t port;
@property (nonatomic, copy) NSString *deviceName;
@property (nonatomic, copy) void (^stopCompletion)(void);

- (instancetype)initWithName:(NSString *)name;
- (BOOL)start:(NSError **)error;
- (void)stop;
- (void)stopWithCompletion:(void (^)(void))completion;

@end

@protocol AirPlayServerDelegate <NSObject>
@optional
- (void)airPlayServer:(AirPlayServer *)server didChangeState:(AirPlayServerState)state;
- (void)airPlayServer:(AirPlayServer *)server didReceiveVideoData:(NSData *)data;
- (void)airPlayServer:(AirPlayServer *)server didReceiveAudioData:(NSData *)data compressionType:(uint8_t)ct rtpTime:(uint32_t)rtpTime;
- (void)airPlayServer:(AirPlayServer *)server didSetVolume:(float)volume;
- (void)airPlayServerAudioDidFlush:(AirPlayServer *)server;
- (void)airPlayServer:(AirPlayServer *)server clientDidConnect:(NSString *)clientName;
- (void)airPlayServer:(AirPlayServer *)server clientDidDisconnect:(NSString *)clientName;
/// The PIN the AirPlay sender must type is on our screen - fired when a
/// client starts pair-setup-pin.
- (void)airPlayServer:(AirPlayServer *)server shouldDisplayPIN:(NSString *)pin;
/// The RTSP listen sockets died (iOS reclaims a suspended app's sockets) and
/// the httpd thread exited. All connections were already torn down. The
/// server accepts nothing until rebuilt - the state machine restarts it.
- (void)airPlayServerListenerDidDie:(AirPlayServer *)server;
@end
