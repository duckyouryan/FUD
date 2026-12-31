#import "UDPDataTransport.h"
#import "Utils/Compat.h"
#import "Utils/FileLogger.h"
#import <arpa/inet.h>
#import <netinet/in.h>
#import <sys/socket.h>
#import <unistd.h>

@implementation UDPDataTransport {
  NSString *_host;
  uint16_t _port;
  NSString *_uuid;
  int _fd;
  dispatch_queue_t _queue;
  dispatch_source_t _readSource;
  BOOL _running;
}

@synthesize port = _port;

- (instancetype)initWithHost:(NSString *)host
                        port:(uint16_t)port
                  deviceUUID:(NSString *)uuid {
  self = [super init];
  if (self) {
    _host = [host copy];
    _port = port;
    _uuid = [uuid copy];
    _fd = -1;
    _queue = dispatch_queue_create("udp.data", DISPATCH_QUEUE_SERIAL);
    // Draining the socket outranks everything else in the app: if this queue
    // loses a scheduling race to the decoder, the kernel buffer overflows and
    // whole frames die (one lost fragment kills a frame). That loss reads as
    // "network" in the stats while being purely local.
    dispatch_set_target_queue(
        _queue,
        dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_HIGH, 0));
  }
  return self;
}

- (void)start {
  dispatch_async(_queue, ^{
    [self _start];
  });
}

- (void)_start {
  if (_running)
    return;

  FLOG(@"[UDP] Starting UDP transport to %@:%d", _host, _port);

  _fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
  if (_fd < 0) {
    FLOG(@"[UDP] ERROR: Failed to create socket");
    return;
  }
  fcntl(_fd, F_SETFL, fcntl(_fd, F_GETFL, 0) | O_NONBLOCK);
  int rcv = 2 * 1024 * 1024;
  setsockopt(_fd, SOL_SOCKET, SO_RCVBUF, &rcv, sizeof(rcv));
  int effective = 0;
  socklen_t effLen = sizeof(effective);
  getsockopt(_fd, SOL_SOCKET, SO_RCVBUF, &effective, &effLen);
  FLOG(@"[UDP] SO_RCVBUF requested %d, got %d", rcv, effective);

  struct sockaddr_in local = {0};
  local.sin_family = AF_INET;
  local.sin_addr.s_addr = INADDR_ANY;
  if (bind(_fd, (struct sockaddr *)&local, sizeof(local)) < 0) {
    FLOG(@"[UDP] ERROR: Failed to bind socket");
    close(_fd);
    _fd = -1;
    return;
  }

  struct sockaddr_in remote = {0};
  remote.sin_family = AF_INET;
  remote.sin_port = htons(_port);
  inet_pton(AF_INET, [_host UTF8String], &remote.sin_addr);
  connect(_fd, (struct sockaddr *)&remote, sizeof(remote));

  NSString *hello = [NSString stringWithFormat:@"UDP_HELLO:%@", _uuid];
  NSData *hd = [hello dataUsingEncoding:NSUTF8StringEncoding];
  ssize_t sent = send(_fd, hd.bytes, hd.length, 0);

  FLOG(@"[UDP] Sent UDP_HELLO to %@:%d (sent %ld bytes)", _host, _port,
       (long)sent);

  // UDP_HELLO is the only thing that retargets the server's video stream;
  // it's a single UDP packet with no ack, so if it's lost the server keeps
  // streaming into the old (possibly dead) path forever. Repeat it a
  // couple of times shortly after start.
  __weak typeof(self) weakHelloSelf = self;
  for (int i = 1; i <= 2; i++) {
    dispatch_after(
        dispatch_time(DISPATCH_TIME_NOW, (int64_t)(i * 400 * NSEC_PER_MSEC)),
        _queue, ^{
          typeof(self) s = weakHelloSelf;
          if (s && s->_running && s->_fd >= 0) {
            send(s->_fd, hd.bytes, hd.length, 0);
          }
        });
  }

  _readSource =
      dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, _fd, 0, _queue);
  // Weak capture to avoid the self -> source -> handler -> self retain
  // cycle; fd captured by value so the socket closes even without self.
  __weak typeof(self) weakSelf = self;
  int readFd = _fd;
  dispatch_source_set_event_handler(_readSource, ^{
    [weakSelf _read];
  });
  dispatch_source_set_cancel_handler(_readSource, ^{
    // Sole owner of the descriptor from here on - see -_stop.
    close(readFd);
    typeof(self) s = weakSelf;
    // Only clear the ivar if it still refers to this descriptor.
    if (s && s->_fd == readFd)
      s->_fd = -1;
  });
  dispatch_resume(_readSource);
  _running = YES;

  FLOG(@"[UDP] UDP transport fully started and listening");
}

- (void)_read {
  uint8_t buf[65536];
  // Drain until EAGAIN, not one packet per wakeup: at ~60fps a frame is
  // 10-15 fragments, so one-event-one-packet meant ~900 GCD wakeups/sec,
  // and on a slow CPU the read side lagged the kernel buffer - the "network"
  // loss and inflated reassembly times were partly this.
  for (;;) {
    ssize_t n = recv(_fd, buf, sizeof(buf), 0);
    if (n <= 0)
      return;
    NSData *d = [[NSData alloc] initWithBytes:buf length:n];
    [self.delegate udpTransport:self didReceiveData:d];
  }
}

- (void)resendHello {
  dispatch_async(_queue, ^{
    if (self->_fd < 0 || !self->_running)
      return;
    NSString *hello = [NSString stringWithFormat:@"UDP_HELLO:%@", self->_uuid];
    NSData *hd = [hello dataUsingEncoding:NSUTF8StringEncoding];
    send(self->_fd, hd.bytes, hd.length, 0);
    FLOG(@"[UDP] Re-sent UDP_HELLO to %@:%d", self->_host, self->_port);
  });
}

- (void)sendStats:(ClientStatsPacket)stats {
  dispatch_async(_queue, ^{
    if (self->_fd < 0) {
      FLOG(@"[UDP] WARNING: Cannot send stats, socket not open");
      return;
    }
    // Stats packet v4 (0x04): 18 bytes, big-endian. Timings are in tenths of
    // a millisecond - assembly/render are routinely well under 1 ms and
    // whole-ms rounding threw that detail away. The two trailing bytes are the
    // decoder load; see ClientStatsPacket.
    uint8_t p[18];
    p[0] = 0x04;
    p[1] = (uint8_t)MIN(255, MAX(0, stats.fps));
    uint16_t lr = (uint16_t)MIN(10000.0, MAX(0.0, stats.lossRate * 10000.0));
    p[2] = (lr >> 8) & 0xFF;
    p[3] = lr & 0xFF;
    uint16_t vals[4] = {
        (uint16_t)MIN(65535.0, MAX(0.0, stats.netMs * 10.0)),
        (uint16_t)MIN(65535.0, MAX(0.0, stats.decodeMs * 10.0)),
        (uint16_t)MIN(65535.0, MAX(0.0, stats.renderMs * 10.0)),
        (uint16_t)MIN(65535.0, MAX(0.0, stats.totalMs * 10.0)),
    };
    for (int i = 0; i < 4; i++) {
        p[4 + i * 2] = (vals[i] >> 8) & 0xFF;
        p[5 + i * 2] = vals[i] & 0xFF;
    }
    uint32_t tp = stats.throughputBps;
    p[12] = (tp >> 24) & 0xFF;
    p[13] = (tp >> 16) & 0xFF;
    p[14] = (tp >> 8) & 0xFF;
    p[15] = tp & 0xFF;
    p[16] = stats.decoderBacklog;
    p[17] = stats.decoderBusyPercent;
    ssize_t sent = send(self->_fd, p, sizeof(p), 0);

    static NSInteger statsCounter = 0;
    if (statsCounter++ % 60 == 0) { // Log every 60 stats (~1 minute)
      FLOG(@"[UDP] Sent stats packet: fps=%d loss=%.1f%% (sent %ld bytes)",
           stats.fps, stats.lossRate * 100, (long)sent);
    }
  });
}

- (void)stop {
  dispatch_async(_queue, ^{
    [self _stop];
  });
}
// Same ownership rule as TCPControlTransport: with a read source alive, only
// its cancel handler may close the socket. Without one (start failed before
// the source was created) nobody else will, so it is closed here.
- (void)_stop {
  _running = NO;
  if (_readSource) {
    dispatch_source_cancel(_readSource);
    FUDDispatchRelease(_readSource);
    _readSource = nil;
    return;
  }
  if (_fd >= 0) {
    close(_fd);
    _fd = -1;
  }
}
- (void)dealloc {
  [self _stop];
}

@end
