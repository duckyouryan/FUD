#import <Foundation/Foundation.h>

// Protocol v4 (PROTOCOL.md): the client announces itself over mDNS
// (_fud._tcp) and listens; the server browses and connects. UUID, protocol
// version and the device description travel in the TXT record; addresses
// come from mDNS resolution, not from guessed broadcast addresses.
@interface ClientAnnouncer : NSObject <NSNetServiceDelegate>

/// The published record is (re)created per start; stop() unregisters it.
- (void)startWithName:(NSString *)name
                 uuid:(NSString *)uuid
                 port:(uint16_t)port
           deviceInfo:(NSDictionary *)device;
- (void)stop;

@end
