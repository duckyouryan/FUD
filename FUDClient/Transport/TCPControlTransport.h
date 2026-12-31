
#import <Foundation/Foundation.h>
#import "VideoDecoder.h"

@class TCPControlTransport;

typedef struct {
  int targetFps;
  int bitrate;  // adaptive ceiling, bits/sec (not a fixed target)
  int width;
  int height;
  uint16_t udpPort;
  int cap;  // DataRateLimits ceiling, bits/sec; -1 if not sent
  // Codec of the incoming stream. Older servers don't send this field; they
  // only ever produced AVC, which is what we default to.
  VideoCodecType codec;
} ServerConfig;

@protocol TCPControlDelegate <NSObject>
- (void)controlDidConnect:(TCPControlTransport *)transport;
- (void)controlDidDisconnect:(TCPControlTransport *)transport;
- (void)control:(TCPControlTransport *)transport
    didReceiveConfig:(ServerConfig)config;
@optional
- (void)controlDidReceivePong:(TCPControlTransport *)transport;
// The server's hello arrives on a connection IT opened to us (v4).
- (void)control:(TCPControlTransport *)transport
    didReceiveHelloV4WithName:(NSString *)name
                        token:(NSString *)token;
// PIN code the user typed into the server's UI (v4).
- (void)control:(TCPControlTransport *)transport didReceivePINCode:(NSString *)code;
// Server is about to tear down and recreate the capture pipeline (quality
// change) - a short gap in video frames is expected, not a stall.
- (void)controlDidAnnounceRestart:(TCPControlTransport *)transport;
@end

@interface TCPControlTransport : NSObject

@property(nonatomic, weak) id<TCPControlDelegate> delegate;
@property(nonatomic, readonly, getter=isConnected) BOOL connected;

/// Wraps an already-accepted socket (the server dialled in, v4). Reading
/// starts only on -startReading, after the delegate is attached.
- (instancetype)initWithAcceptedSocket:(int)fd serverIP:(NSString *)ip;
- (void)startReading;
- (void)disconnect;
/// Serializes `object` as one JSON line - the normal way to talk to the
/// server (PROTOCOL.md).
- (void)sendObject:(NSDictionary *)object;
/// Raw line, newline appended. Only for something already serialized.
- (void)sendLine:(NSString *)line;

@end
