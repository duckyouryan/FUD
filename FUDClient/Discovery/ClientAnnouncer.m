#import "ClientAnnouncer.h"
#import "Utils/FileLogger.h"
#import "Utils/Compat.h"
#import <UIKit/UIKit.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <arpa/inet.h>

// Usable IPv4 addresses of the device, link-local (USB) first. These are
// what the server dials; putting them into the TXT record makes the cable
// path deterministic instead of depending on whether iOS happens to be
// publishing a link-local A record for the hostname right now (it flaps).
static NSArray<NSString *> *UsableIPv4Addrs(void) {
  NSMutableArray<NSString *> *linkLocal = [NSMutableArray new];
  NSMutableArray<NSString *> *other = [NSMutableArray new];
  struct ifaddrs *list = NULL;
  if (getifaddrs(&list) == 0) {
    for (struct ifaddrs *ifa = list; ifa; ifa = ifa->ifa_next) {
      if (!ifa->ifa_addr || ifa->ifa_addr->sa_family != AF_INET)
        continue;
      if (!(ifa->ifa_flags & IFF_UP) || (ifa->ifa_flags & IFF_LOOPBACK))
        continue;
      const char *name = ifa->ifa_name;
      if (strncmp(name, "en", 2) != 0 && strncmp(name, "bridge", 6) != 0)
        continue;
      struct sockaddr_in *in = (struct sockaddr_in *)ifa->ifa_addr;
      char buf[INET_ADDRSTRLEN];
      if (!inet_ntop(AF_INET, &in->sin_addr, buf, sizeof(buf)))
        continue;
      NSString *ip = [NSString stringWithUTF8String:buf];
      if ((ntohl(in->sin_addr.s_addr) >> 16) == 0xA9FE)  // 169.254/16
        [linkLocal addObject:ip];
      else
        [other addObject:ip];
    }
    freeifaddrs(list);
  }
  [linkLocal addObjectsFromArray:other];
  return linkLocal;
}

@implementation ClientAnnouncer {
  NSNetService *_service;
  NSString *_name;
  NSString *_uuid;
  uint16_t _port;
  NSDictionary *_device;
  // Interface-set watch: the TXT's usb flag and ip list are a publish-time
  // snapshot, but a cable can be plugged in (or trusted) after app start.
  // Re-publish when the address set actually changes.
  NSArray<NSString *> *_publishedIPs;
  dispatch_source_t _watchTimer;
}

- (void)startWithName:(NSString *)name
                 uuid:(NSString *)uuid
                 port:(uint16_t)port
           deviceInfo:(NSDictionary *)device {
  _name = [name copy];
  _uuid = [uuid copy];
  _port = port;
  _device = [device copy];

  [self _republish];
  [self _startWatching];

  // startWithName doubles as "re-start with these params" (the view
  // controller reuses one announcer), so make the observer idempotent.
  [[NSNotificationCenter defaultCenter] removeObserver:self];
  [[NSNotificationCenter defaultCenter]
      addObserver:self
         selector:@selector(_appDidBecomeActive)
             name:UIApplicationDidBecomeActiveNotification
           object:nil];
}

- (void)stop {
  [_service stop];
  _service = nil;
  if (_watchTimer) {
    dispatch_source_cancel(_watchTimer);
    FUDDispatchRelease(_watchTimer);
    _watchTimer = nil;
  }
  [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)dealloc {
  [self stop];
}

- (void)_startWatching {
  if (_watchTimer)
    return;
  _watchTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                       dispatch_get_main_queue());
  dispatch_source_set_timer(_watchTimer,
                            dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC),
                            10 * NSEC_PER_SEC, NSEC_PER_SEC);
  __weak typeof(self) weakSelf = self;
  dispatch_source_set_event_handler(_watchTimer, ^{
    [weakSelf _republishIfInterfacesChanged];
  });
  dispatch_resume(_watchTimer);
}

- (void)_appDidBecomeActive {
  // Returning from background: NSNetService announcements do not survive
  // suspension, so re-publish unconditionally, not only on a diff.
  [self _republish];
}

- (void)_republishIfInterfacesChanged {
  NSArray<NSString *> *now = UsableIPv4Addrs();
  if (_publishedIPs && [now isEqualToArray:_publishedIPs])
    return;
  FLOG(@"[Announcer] interfaces changed (%@ -> %@), re-publishing",
       _publishedIPs ? [_publishedIPs componentsJoinedByString:@","] : @"none",
       [now componentsJoinedByString:@","]);
  [self _republish];
}

- (void)_republish {
  [_service stop];

  NSArray<NSString *> *ips = UsableIPv4Addrs();
  _publishedIPs = ips;

  NSNetService *svc = [[NSNetService alloc] initWithDomain:@"local."
                                                      type:@"_fud._tcp."
                                                      name:_name ?: @"FUD"
                                                      port:(int)_port];
  NSMutableDictionary *txt = [NSMutableDictionary new];
  txt[@"uuid"] = [_uuid ?: @"" dataUsingEncoding:NSUTF8StringEncoding];
  txt[@"v"] = [@"4" dataUsingEncoding:NSUTF8StringEncoding];
  // The port lives in the SRV record too, but a Bonjour service endpoint
  // doesn't expose it on this side - so it goes into TXT as well.
  txt[@"port"] = [[NSString stringWithFormat:@"%d", _port]
      dataUsingEncoding:NSUTF8StringEncoding];
  BOOL hasUSB = NO;
  for (NSString *ip in ips) {
    if ([ip hasPrefix:@"169.254."]) {
      hasUSB = YES;
      break;
    }
  }
  if (hasUSB)
    txt[@"usb"] = [@"1" dataUsingEncoding:NSUTF8StringEncoding];
  if (ips.count)
    txt[@"ip"] = [[ips componentsJoinedByString:@","]
        dataUsingEncoding:NSUTF8StringEncoding];
  [svc setTXTRecordData:[NSNetService dataFromTXTRecordDictionary:txt]];
  svc.delegate = self;
  [svc publish];
  _service = svc;

  FLOG(@"[Announcer] Publishing _fud._tcp as %@ (%@)", _name,
       [ips componentsJoinedByString:@","]);
}

- (void)netService:(NSNetService *)sender
     didNotPublish:(NSDictionary *)errorDict {
  FLOG(@"[Announcer] publish failed: %@", errorDict);
  // -72000 fires when a publish is still settling or the network stack is
  // mid-flap (interface change, resume from suspension). One bounded retry
  // after a beat, instead of staying unpublished until the next diff.
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC),
                 dispatch_get_main_queue(), ^{
    if (self->_service == sender)
      [self _republish];
  });
}

@end
