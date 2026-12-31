#import "ConnectionInfo.h"
#import "Utils/Compat.h"
#import <arpa/inet.h>
#import <ifaddrs.h>
#import <net/if.h>
#import <netinet/in.h>

@implementation ConnectionInfo

- (instancetype)initWithIP:(NSString *)ip port:(uint16_t)port {
  self = [super init];
  if (self) {
    _ipAddress = [ip copy];
    _port = port;
    _state = ConnectionStateConnecting;
    _lastPongTime = 0;

    // Determine priority based on IP address
    if ([self isLinkLocal]) {
      _priority = IPPriorityLinkLocal;
    } else if ([ip hasPrefix:@"192.168."] || [ip hasPrefix:@"10."] ||
               [ip hasPrefix:@"172."]) {
      _priority = IPPriorityWiFi;
    } else {
      _priority = IPPriorityOther;
    }
  }
  return self;
}

- (BOOL)isLinkLocal {
  return [_ipAddress hasPrefix:@"169.254."];
}

+ (BOOL)deviceHasLinkLocalLink {
  struct ifaddrs *list = NULL;
  if (getifaddrs(&list) != 0)
    return NO;

  BOOL found = NO;
  for (struct ifaddrs *i = list; i && !found; i = i->ifa_next) {
    if (!i->ifa_addr || i->ifa_addr->sa_family != AF_INET)
      continue;
    if (!(i->ifa_flags & IFF_UP) || (i->ifa_flags & IFF_LOOPBACK))
      continue;
    uint32_t a = ntohl(((struct sockaddr_in *)i->ifa_addr)->sin_addr.s_addr);
    found = (a >> 16) == 0xA9FE; // 169.254.0.0/16
  }
  freeifaddrs(list);
  return found;
}

+ (NSArray<NSString *> *)usableIPs:(NSArray<NSString *> *)ips {
  BOOL wired = [self deviceHasLinkLocalLink];
  if (wired)
    return ips ?: @[];

  NSMutableArray *out = [NSMutableArray new];
  for (NSString *ip in ips) {
    if (![ip hasPrefix:@"169.254."])
      [out addObject:ip];
  }
  return out;
}

- (void)dealloc {
  if (_heartbeatTimer) {
    dispatch_source_cancel(_heartbeatTimer);
    FUDDispatchRelease(_heartbeatTimer);
    _heartbeatTimer = nil;
  }
  if (_pongTimeoutTimer) {
    dispatch_source_cancel(_pongTimeoutTimer);
    FUDDispatchRelease(_pongTimeoutTimer);
    _pongTimeoutTimer = nil;
  }
}

@end
