
#import <Foundation/Foundation.h>

@class UDPDataTransport;

// Full pipeline breakdown sent to the server every second. The server needs
// the per-stage split (net vs decode vs render) to tell an overloaded link
// from an overloaded iPad, and the throughput to know whether the link
// actually has headroom.
typedef struct {
  int fps;
  double lossRate;
  double netMs;     // reassembly: first packet -> complete frame
  double decodeMs;
  double renderMs;
  double totalMs;
  uint32_t throughputBps;
  // Decoder load - the pair that says whether this device is keeping up, which
  // fps alone cannot (the server may simply have had fewer frames to send) and
  // decode latency cannot either (it is pipeline depth, not capacity).
  uint8_t decoderBacklog;
  uint8_t decoderBusyPercent;
} ClientStatsPacket;

@protocol UDPDataDelegate <NSObject>
- (void)udpTransport:(UDPDataTransport *)transport
      didReceiveData:(NSData *)data;
@end

@interface UDPDataTransport : NSObject

@property(nonatomic, weak) id<UDPDataDelegate> delegate;
@property(nonatomic, readonly) uint16_t port;

- (instancetype)initWithHost:(NSString *)host
                        port:(uint16_t)port
                  deviceUUID:(NSString *)uuid;
- (void)start;
- (void)stop;
- (void)sendStats:(ClientStatsPacket)stats;
// Re-announce this transport to the server (UDP_HELLO) - used when the
// stream stalls: heals a lost hello or a stale UDP target server-side.
- (void)resendHello;

@end
