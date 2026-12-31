#import <Foundation/Foundation.h>
#import <os/object.h>

@class TCPControlTransport;

typedef NS_ENUM(NSInteger, ConnectionState) {
  ConnectionStateConnecting,
  ConnectionStateAlive,
  ConnectionStateDead
};

typedef NS_ENUM(NSInteger, IPPriority) {
  IPPriorityLinkLocal = 1, // Best - USB direct connection
  IPPriorityWiFi = 2,
  IPPriorityOther = 3 // Worst
};

/// Tracks a single TCP connection to one server IP
@interface ConnectionInfo : NSObject

@property(nonatomic, strong) NSString *ipAddress;
@property(nonatomic, assign) uint16_t port;
@property(nonatomic, strong) TCPControlTransport *transport;
@property(nonatomic, assign) ConnectionState state;
@property(nonatomic, assign) IPPriority priority;
@property(nonatomic, assign) CFAbsoluteTime lastPongTime;
// dispatch_source_t is an Objective-C object only when compiling for iOS 6+;
// the .deb build targets 5.1, where these must be assign and get an explicit
// dispatch_release (see FUDDispatchRelease in Utils/Compat.h).
#if OS_OBJECT_USE_OBJC
@property(nonatomic, strong) dispatch_source_t heartbeatTimer;
@property(nonatomic, strong) dispatch_source_t pongTimeoutTimer;
#else
@property(nonatomic, assign) dispatch_source_t heartbeatTimer;
@property(nonatomic, assign) dispatch_source_t pongTimeoutTimer;
#endif

- (instancetype)initWithIP:(NSString *)ip port:(uint16_t)port;
- (BOOL)isLinkLocal;

/// YES when this device has an IPv4 link-local address of its own, i.e. a
/// direct cable link is actually up here.
+ (BOOL)deviceHasLinkLocalLink;

/// Drops server addresses this device has no way to reach - currently the
/// 169.254.x ones when no cable is attached on our side. The server announces
/// every address it has (it cannot know our routing table); this is where that
/// list is narrowed to what will actually connect, so we neither waste the
/// connect budget nor claim a wired link we don't have.
+ (NSArray<NSString *> *)usableIPs:(NSArray<NSString *> *)ips;

@end
