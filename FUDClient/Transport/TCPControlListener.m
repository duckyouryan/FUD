#import "TCPControlListener.h"
#import "TCPControlTransport.h"
#import "Utils/Compat.h"
#import "Utils/FileLogger.h"
#import <arpa/inet.h>
#import <netinet/in.h>
#import <netinet/tcp.h>
#import <sys/socket.h>
#import <unistd.h>

@implementation TCPControlListener {
  int _fd;
  uint16_t _port;
  dispatch_queue_t _queue;
  dispatch_source_t _acceptSource;
}

- (instancetype)init {
  self = [super init];
  if (self) {
    _fd = -1;
    _queue = dispatch_queue_create("tcp.listener", DISPATCH_QUEUE_SERIAL);
  }
  return self;
}

- (void)startOnPort:(uint16_t)port {
  _port = port;
  dispatch_async(_queue, ^{
    [self _start];
  });
}

- (void)stop {
  dispatch_async(_queue, ^{
    [self _stop];
  });
}

- (void)_start {
  if (_fd >= 0)
    return;

  _fd = socket(AF_INET, SOCK_STREAM, 0);
  if (_fd < 0) {
    FLOG(@"[Listener] socket() failed");
    return;
  }
  int yes = 1;
  setsockopt(_fd, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));
  fcntl(_fd, F_SETFL, fcntl(_fd, F_GETFL, 0) | O_NONBLOCK);

  struct sockaddr_in addr = {0};
  addr.sin_family = AF_INET;
  addr.sin_addr.s_addr = INADDR_ANY;
  addr.sin_port = htons(_port);

  if (bind(_fd, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
    FLOG(@"[Listener] bind :%d failed (%s), retrying", _port,
         strerror(errno));
    close(_fd);
    _fd = -1;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), _queue,
                   ^{
                     [self _start];
                   });
    return;
  }
  if (listen(_fd, 4) < 0) {
    FLOG(@"[Listener] listen failed (%s)", strerror(errno));
    close(_fd);
    _fd = -1;
    return;
  }

  __weak typeof(self) weakSelf = self;
  int listenFd = _fd;
  _acceptSource =
      dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, listenFd, 0, _queue);
  dispatch_source_set_event_handler(_acceptSource, ^{
    [weakSelf _accept];
  });
  // Owns the descriptor BY VALUE: reading the _fd ivar here raced _stop
  // clearing it, the socket leaked, and every later rebind failed with
  // EADDRINUSE forever (seen as the bind-retry storm after a background
  // cycle). The serial queue keeps the ordering: this handler runs before
  // any later _start can reuse the number.
  dispatch_source_set_cancel_handler(_acceptSource, ^{
    close(listenFd);
    typeof(self) s = weakSelf;
    if (s && s->_fd == listenFd)
      s->_fd = -1;
  });
  dispatch_resume(_acceptSource);

  FLOG(@"[Listener] Control TCP on :%d", _port);
}

- (void)_stop {
  if (_acceptSource) {
    dispatch_source_cancel(_acceptSource);
    FUDDispatchRelease(_acceptSource);
    _acceptSource = nil;  // cancel handler owns the fd (captured by value)
  }
  _fd = -1;
}

- (void)_accept {
  for (;;) {
    struct sockaddr_in peer = {0};
    socklen_t plen = sizeof(peer);
    int c = accept(_fd, (struct sockaddr *)&peer, &plen);
    if (c < 0)
      return;  // EAGAIN

    int yes = 1;
    setsockopt(c, IPPROTO_TCP, TCP_NODELAY, &yes, sizeof(yes));
    fcntl(c, F_SETFL, fcntl(c, F_GETFL, 0) | O_NONBLOCK);

    char ipbuf[INET_ADDRSTRLEN] = {0};
    inet_ntop(AF_INET, &peer.sin_addr, ipbuf, sizeof(ipbuf));
    NSString *ip = [NSString stringWithUTF8String:ipbuf];
    FLOG(@"[Listener] Accepted control connection from %@", ip);

    TCPControlTransport *t =
        [[TCPControlTransport alloc] initWithAcceptedSocket:c serverIP:ip];
    id<TCPControlListenerDelegate> d = self.delegate;
    dispatch_async(dispatch_get_main_queue(), ^{
      [d listener:self didAcceptTransport:t fromIP:ip];
    });
  }
}

- (void)dealloc {
  [self _stop];
}

@end
