#import "AirPlayStateMachine.h"
#import "AirPlayServer.h"
#import "FileLogger.h"
#import "Utils/Compat.h"
#import <os/object.h>

// dispatch objects are Objective-C objects only when compiling for iOS 6+;
// the .deb build targets 5.1, where they must be assign and get an explicit
// dispatch_release (see FUDDispatchRelease in Utils/Compat.h).
#if OS_OBJECT_USE_OBJC
#define GCD_PROPERTY strong
#else
#define GCD_PROPERTY assign
#endif

@interface AirPlayStateMachine () <AirPlayServerDelegate>
@property (nonatomic, strong) AirPlayServer *server;
@property (nonatomic, GCD_PROPERTY) dispatch_queue_t stateQueue;
@property (nonatomic, readwrite) AirPlayState currentState;
@property (nonatomic, readwrite) NSString *deviceName;
@property (nonatomic, readwrite) int port;
@property (nonatomic, GCD_PROPERTY) dispatch_semaphore_t stateSemaphore;
@end

@implementation AirPlayStateMachine

- (instancetype)initWithDeviceName:(NSString *)deviceName {
    self = [super init];
    if (self) {
        _deviceName = deviceName;
        _currentState = AirPlayStateIdle;
        _stateQueue = dispatch_queue_create("com.airplay.statemachine", DISPATCH_QUEUE_SERIAL);
        _stateSemaphore = dispatch_semaphore_create(1);
    }
    return self;
}

// MARK: - Public API (queue hops)

// "Ensure the receiver is on the air", not "restart": starting over an
// already-running server used to replace the AirPlayServer object without
// stopping the old one first - the old httpd died mid-rebind and, worse,
// its queued conn teardown callbacks then dereferenced the freed server.
- (void)start {
    dispatch_sync(_stateQueue, ^{
        [self _startOnQueue];
    });
}

- (void)stop {
    dispatch_sync(_stateQueue, ^{
        [self _stopOnQueue];
    });
}

- (void)restartWithName:(NSString *)name {
    dispatch_sync(_stateQueue, ^{
        [self _restartOnQueueWithName:name];
    });
}

// MARK: - On-queue bodies (never dispatch from these)

- (void)_startOnQueue {
    dispatch_semaphore_wait(_stateSemaphore, DISPATCH_TIME_FOREVER);

    // Only Idle (fresh/stopped) and Error (a failed start worth retrying)
    // may start. Anything else means a server object already exists and is
    // doing something - replacing it underneath the C stack is the race
    // this guard exists to kill.
    if (_currentState != AirPlayStateIdle && _currentState != AirPlayStateError) {
        FLOG(@"[StateMachine] start ignored, state %ld", (long)_currentState);
        dispatch_semaphore_signal(_stateSemaphore);
        return;
    }
    if (_server) {
        // A failed start leaves a half-initialised server behind.
        [self _stopServerOnQueue];
    }

    [self _transitionToState:AirPlayStateStarting];
    [self _startServerOnQueue];

    dispatch_semaphore_signal(_stateSemaphore);
}

- (void)_stopOnQueue {
    dispatch_semaphore_wait(_stateSemaphore, DISPATCH_TIME_FOREVER);

    if (_currentState == AirPlayStateIdle) {
        dispatch_semaphore_signal(_stateSemaphore);
        return;
    }

    [self _transitionToState:AirPlayStateIdle];
    [self _stopServerOnQueue];

    dispatch_semaphore_signal(_stateSemaphore);
}

- (void)_restartOnQueueWithName:(NSString *)name {
    dispatch_semaphore_wait(_stateSemaphore, DISPATCH_TIME_FOREVER);

    if (_server) {
        [self _transitionToState:AirPlayStateDisconnecting];
        [self _stopServerOnQueue];
    }

    _deviceName = name;

    [self _transitionToState:AirPlayStateStarting];
    [self _startServerOnQueue];

    dispatch_semaphore_signal(_stateSemaphore);
}

// MARK: - Server create/teardown primitives

- (void)_startServerOnQueue {
    _server = [[AirPlayServer alloc] initWithName:_deviceName];
    _server.delegate = self;

    NSError *error = nil;
    BOOL started = [_server start:&error];

    if (started) {
        _port = _server.port;
        [self _transitionToState:AirPlayStateRunning];
    } else {
        [self _transitionToState:AirPlayStateError];
        [self.delegate stateMachineDidEncounterError:error];
    }
}

// Wait for the real teardown: -[AirPlayServer stop] only queues the C-core
// shutdown, and a start right after used to race the old httpd still holding
// the port and the mDNS registration.
- (void)_stopServerOnQueue {
    if (!_server) return;
    dispatch_semaphore_t stopDone = dispatch_semaphore_create(0);
    [_server stopWithCompletion:^{
        dispatch_semaphore_signal(stopDone);
    }];
    dispatch_semaphore_wait(stopDone, DISPATCH_TIME_FOREVER);
    FUDDispatchRelease(stopDone);
    _server = nil;
}

- (void)handleClientConnected:(NSString *)clientName {
    dispatch_sync(_stateQueue, ^{
        dispatch_semaphore_wait(_stateSemaphore, DISPATCH_TIME_FOREVER);

        if (_currentState == AirPlayStateRunning) {
            [self _transitionToState:AirPlayStateConnected];
        }

        dispatch_semaphore_signal(_stateSemaphore);
    });
}

- (void)handleClientDisconnected:(NSString *)clientName {
    dispatch_sync(_stateQueue, ^{
        dispatch_semaphore_wait(_stateSemaphore, DISPATCH_TIME_FOREVER);

        if (_currentState == AirPlayStateConnected || _currentState == AirPlayStateStreaming) {
            [self _transitionToState:AirPlayStateDisconnecting];
            [self _transitionToState:AirPlayStateRunning];
        }

        dispatch_semaphore_signal(_stateSemaphore);
    });
}

- (void)handleVideoData:(NSData *)data {
    dispatch_async(_stateQueue, ^{
        dispatch_semaphore_wait(_stateSemaphore, DISPATCH_TIME_FOREVER);

        if (_currentState == AirPlayStateConnected) {
            [self _transitionToState:AirPlayStateStreaming];
        }

        dispatch_semaphore_signal(_stateSemaphore);
    });

    if ([self.delegate respondsToSelector:@selector(stateMachine:didReceiveVideoData:)]) {
        [self.delegate stateMachine:self didReceiveVideoData:data];
    }
}

- (void)_transitionToState:(AirPlayState)state {
    if (_currentState == state) return;

    FLOG(@"[StateMachine] Transition: %ld -> %ld", (long)_currentState, (long)state);
    _currentState = state;

    dispatch_async(dispatch_get_main_queue(), ^{
        [self.delegate stateMachineDidChangeState:state];
    });
}

#pragma mark - AirPlayServerDelegate

- (void)airPlayServer:(AirPlayServer *)server didChangeState:(AirPlayServerState)state {
    // Server state changes are handled internally
}

- (void)airPlayServer:(AirPlayServer *)server shouldDisplayPIN:(NSString *)pin {
    FLOG(@"[StateMachine] shouldDisplayPIN %@, delegate=%@", pin, self.delegate);
    if ([self.delegate respondsToSelector:@selector(stateMachine:shouldDisplayPIN:)]) {
        [self.delegate stateMachine:self shouldDisplayPIN:pin];
    }
}

- (void)airPlayServer:(AirPlayServer *)server didReceiveVideoData:(NSData *)data {
    [self handleVideoData:data];
}

- (void)airPlayServer:(AirPlayServer *)server didReceiveAudioData:(NSData *)data
     compressionType:(uint8_t)ct rtpTime:(uint32_t)rtpTime {
    if ([self.delegate respondsToSelector:@selector(stateMachine:didReceiveAudioData:compressionType:rtpTime:)]) {
        [self.delegate stateMachine:self didReceiveAudioData:data compressionType:ct rtpTime:rtpTime];
    }
}

- (void)airPlayServer:(AirPlayServer *)server didSetVolume:(float)volume {
    if ([self.delegate respondsToSelector:@selector(stateMachine:didSetVolume:)]) {
        [self.delegate stateMachine:self didSetVolume:volume];
    }
}

- (void)airPlayServerAudioDidFlush:(AirPlayServer *)server {
    if ([self.delegate respondsToSelector:@selector(stateMachineAudioDidFlush:)]) {
        [self.delegate stateMachineAudioDidFlush:self];
    }
}

- (void)airPlayServer:(AirPlayServer *)server clientDidConnect:(NSString *)clientName {
    [self handleClientConnected:clientName];
}

- (void)airPlayServer:(AirPlayServer *)server clientDidDisconnect:(NSString *)clientName {
    [self handleClientDisconnected:clientName];
}

// The listen sockets died underneath the running server (iOS socket reclaim
// after suspension): every connection was already torn down, so this is a
// plain rebuild. Async onto the state queue: the callback fires from the
// dying httpd thread, and the restart's stop joins that thread - a sync hop
// would deadlock.
- (void)airPlayServerListenerDidDie:(AirPlayServer *)server {
    FLOG(@"[StateMachine] listener died, rebuilding AirPlay server");
    dispatch_async(_stateQueue, ^{
        if (self->_server != server) return;  // a newer server already took over
        if (self->_currentState == AirPlayStateIdle) return;  // deliberately stopped
        [self _restartOnQueueWithName:self->_deviceName];
    });
}

@end
