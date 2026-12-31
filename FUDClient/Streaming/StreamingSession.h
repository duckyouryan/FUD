
#import "FrameRenderer.h"
#import "TCPControlTransport.h"
#import "VideoDecoder.h"  // VideoCodecType
#import "StreamingStats.h"
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>  // UIEdgeInsets

/// Wire protocol version: 4 (server-initiated). See PROTOCOL.md.
#define FUD_PROTOCOL_VERSION 4

@class StreamingSession;

typedef NS_ENUM(NSInteger, SessionConnectionState) {
  SessionConnectionStateDisconnected,
  SessionConnectionStateConnecting,
  SessionConnectionStateConnected,
  SessionConnectionStateReconnecting
};

@protocol StreamingSessionDelegate <NSObject>
- (void)sessionDidConnect:(StreamingSession *)session;
- (void)sessionDidDisconnect:(StreamingSession *)session;
- (void)session:(StreamingSession *)session
    didChangeConnectionState:(SessionConnectionState)state;
- (void)session:(StreamingSession *)session
    didStartStreamingWithSize:(CGSize)size;
- (void)session:(StreamingSession *)session
    didUpdateStats:(StreamingStats *)stats;
- (void)session:(StreamingSession *)session didEncounterError:(NSError *)error;
- (void)session:(StreamingSession *)session didAuthenticate:(BOOL)success;
@optional
// v4: WE show the PIN; the user types it into the server's UI.
- (void)session:(StreamingSession *)session shouldDisplayPIN:(NSString *)pin;
// healthy == NO: connection is up but no video frames have arrived for a
// couple of seconds (stalled stream); YES: frames flowing again.
- (void)session:(StreamingSession *)session
    didChangeStreamHealth:(BOOL)healthy;
@end

@interface StreamingSession : NSObject

@property(nonatomic, weak) id<StreamingSessionDelegate> delegate;
@property(nonatomic, readonly) FrameRenderer *renderer;
@property(nonatomic, readonly) StreamingStats *stats;
@property(nonatomic, readonly, getter=isConnected) BOOL connected;
@property(nonatomic, readonly, getter=isStreaming) BOOL streaming;
@property(nonatomic, readonly, getter=isAuthenticated) BOOL authenticated;
@property(nonatomic, readonly) SessionConnectionState connectionState;
/// v4: this session was accepted (server dialled in), not connected out.
@property(nonatomic, readonly) BOOL isAcceptedSession;

@property(nonatomic, readonly) int targetFps;
// AverageBitRate target reported by the server, bits/sec.
@property(nonatomic, readonly) int targetBitrate;
// Server-side DataRateLimits ceiling in bits/sec; -1 if not reported.
@property(nonatomic, readonly) int targetCap;
@property(nonatomic, readonly) int targetWidth;
@property(nonatomic, readonly) int targetHeight;
@property(nonatomic, readonly) NSString *currentStreamingIP;
/// Codec the server is currently sending, as announced in CONFIG. Shown in
/// the debug overlay so it is visible which one is actually in use.
@property(nonatomic, readonly) VideoCodecType codec;

- (void)disconnect;

/// v4: attach a connection the SERVER opened to us (reversed flow). The
/// session then waits for the server's hello; auth runs the other way
/// (we show the PIN, the server answers with it).
- (void)attachAcceptedTransport:(TCPControlTransport *)transport
                       serverIP:(NSString *)ip;

/// Safe-area insets of the streaming view, in points, in the orientation we
/// display in. The view controller hands them over once it has laid out; until
/// it does (or on iOS < 11, where there is no such thing) the server is told
/// nothing rather than being told zeros - it picks the stream shape
/// differently for "measured, no insets" and "device can't say".
- (void)setSafeAreaInsets:(UIEdgeInsets)insets;

/// The PROTOCOL.md §3 device description, usable before any session exists
/// (the v4 announcer broadcasts it). `known == NO` omits safeArea.
+ (NSDictionary *)deviceObjectWithSafeArea:(UIEdgeInsets)insets
                                     known:(BOOL)known;

@end
