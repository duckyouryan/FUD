#import <Foundation/Foundation.h>

@class TCPControlListener;
@class TCPControlTransport;

@protocol TCPControlListenerDelegate <NSObject>
- (void)listener:(TCPControlListener *)listener
    didAcceptTransport:(TCPControlTransport *)transport
                fromIP:(NSString *)ip;
@end

// Protocol v4: the client listens, the server dials in. One accepted socket
// becomes one TCPControlTransport (accepted-socket init).
@interface TCPControlListener : NSObject

@property(nonatomic, weak) id<TCPControlListenerDelegate> delegate;

- (void)startOnPort:(uint16_t)port;
- (void)stop;

@end
