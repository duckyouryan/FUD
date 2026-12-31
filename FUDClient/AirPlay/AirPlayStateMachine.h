#import <Foundation/Foundation.h>

typedef NS_ENUM(NSInteger, AirPlayState) {
    AirPlayStateIdle,
    AirPlayStateStarting,
    AirPlayStateRunning,
    AirPlayStateConnected,
    AirPlayStateStreaming,
    AirPlayStateDisconnecting,
    AirPlayStateError
};

@class AirPlayStateMachine;

@protocol AirPlayStateMachineDelegate <NSObject>
- (void)stateMachineDidChangeState:(AirPlayState)state;
- (void)stateMachineDidEncounterError:(NSError *)error;
@optional
- (void)stateMachine:(AirPlayStateMachine *)stateMachine didReceiveVideoData:(NSData *)data;
- (void)stateMachine:(AirPlayStateMachine *)stateMachine didReceiveAudioData:(NSData *)data compressionType:(uint8_t)ct rtpTime:(uint32_t)rtpTime;
- (void)stateMachine:(AirPlayStateMachine *)stateMachine didSetVolume:(float)volume;
- (void)stateMachineAudioDidFlush:(AirPlayStateMachine *)stateMachine;
/// An AirPlay sender is pairing: show the PIN it must type.
- (void)stateMachine:(AirPlayStateMachine *)stateMachine shouldDisplayPIN:(NSString *)pin;
@end

@interface AirPlayStateMachine : NSObject

@property (nonatomic, weak) id<AirPlayStateMachineDelegate> delegate;
@property (nonatomic, readonly) AirPlayState currentState;
@property (nonatomic, readonly) NSString *deviceName;
@property (nonatomic, readonly) int port;

- (instancetype)initWithDeviceName:(NSString *)deviceName;
- (void)start;
- (void)stop;
- (void)restartWithName:(NSString *)name;
- (void)handleClientConnected:(NSString *)clientName;
- (void)handleClientDisconnected:(NSString *)clientName;
- (void)handleVideoData:(NSData *)data;

@end
