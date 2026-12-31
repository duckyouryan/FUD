#import "TCPControlTransport.h"
#import "FileLogger.h"
#import "Utils/Compat.h"
#import <arpa/inet.h>
#import <netinet/in.h>
#import <netinet/tcp.h>
#import <sys/socket.h>
#import <syslog.h>
#import <unistd.h>

@implementation TCPControlTransport {
  NSString *_host;
  uint16_t _port;
  int _fd;
  dispatch_queue_t _queue;
  dispatch_source_t _readSource;
  NSMutableData *_readBuffer;
}

// v4: the server connects to US (PROTOCOL.md, reversed flow). The fd is
// already an accepted, connected socket. Reading does NOT start here: the
// delegate is attached after init, and starting the read source in init
// raced it - the hello already sitting in the socket was parsed with a nil
// delegate and silently dropped. Call -startReading after setting it.
- (instancetype)initWithAcceptedSocket:(int)fd serverIP:(NSString *)ip {
  self = [super init];
  if (self) {
    _host = [ip copy];
    _port = 0;
    _fd = fd;
    _connected = YES;
    _queue = dispatch_queue_create("tcp.control", DISPATCH_QUEUE_SERIAL);
    _readBuffer = [NSMutableData new];
  }
  return self;
}

- (void)startReading {
  dispatch_async(_queue, ^{
    [self _startReadSource];
  });
}

// The cancel handler is the sole owner of the fd.
- (void)_startReadSource {
  _readSource =
      dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, _fd, 0, _queue);
  // Weak capture: a strong self here formed a retain cycle
  // (self -> _readSource -> handler -> self), so a transport whose owner
  // forgot to call disconnect leaked together with its socket.
  __weak typeof(self) weakSelf = self;
  int readFd = _fd;
  dispatch_source_set_event_handler(_readSource, ^{
    [weakSelf _readAvailable];
  });
  dispatch_source_set_cancel_handler(_readSource, ^{
    // fd captured by value: it must be closed even if self is already gone.
    // From here on this handler is the ONLY owner of the descriptor - see
    // -_disconnect for why closing it anywhere else is fatal rather than
    // merely wrong.
    close(readFd);
    typeof(self) s = weakSelf;
    // Only clear the ivar if it still refers to this descriptor: a reconnect
    // may already have put a fresh socket there, and -1 would strand it.
    if (s && s->_fd == readFd)
      s->_fd = -1;
  });
  dispatch_resume(_readSource);
}

- (void)sendObject:(NSDictionary *)object {
  NSError *err = nil;
  NSData *data = [NSJSONSerialization dataWithJSONObject:object options:0 error:&err];
  if (!data) {
    FLOG(@"[TCP] Cannot serialize %@: %@", [object objectForKey:@"t"], err);
    return;
  }
  NSString *line = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
  if (line)
    [self sendLine:line];
}

- (void)sendLine:(NSString *)line {
  dispatch_async(_queue, ^{
    if (self->_fd < 0)
      return;
    NSString *msg = [line stringByAppendingString:@"\n"];
    NSData *data = [msg dataUsingEncoding:NSUTF8StringEncoding];
    // The socket is non-blocking, so send() may write only part of the
    // line (the next line would then glue onto the tail and corrupt the
    // line-based protocol) or fail with EAGAIN (previously the whole line
    // - possibly an AUTH:<pin> - was silently dropped). Loop until the full
    // line is out, briefly backing off on EAGAIN, bounded so a dead link
    // can't wedge this serial queue.
    const uint8_t *bytes = data.bytes;
    NSUInteger off = 0;
    int retries = 0;
    while (off < data.length) {
      ssize_t sent = send(self->_fd, bytes + off, data.length - off, 0);
      if (sent > 0) {
        off += (NSUInteger)sent;
        continue;
      }
      if (sent < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
        if (++retries > 200) { // ~1s total
          FLOG(@"[TCP] send() stalled to %@:%d, treating link as dead",
               self->_host, self->_port);
          [self _handleDisconnect];
          return;
        }
        usleep(5000);
        continue;
      }
      // Real failure (e.g. EHOSTUNREACH/ENETDOWN when the USB cable is
      // unplugged) - treat the same as a read failure so heartbeat/failover
      // notice the dead link.
      FLOG(@"[TCP] send() failed to %@:%d - %s", self->_host, self->_port,
           strerror(errno));
      [self _handleDisconnect];
      return;
    }
  });
}

- (void)_readAvailable {
  uint8_t buf[4096];
  ssize_t n = recv(_fd, buf, sizeof(buf), 0);
  if (n <= 0) {
    [self _handleDisconnect];
    return;
  }
  // Bring-up diagnostic for the v4 (accepted-socket) path.
  FLOG(@"[TCP] read %ld bytes from %@: %.60s", (long)n, _host, buf);
  [_readBuffer appendBytes:buf length:n];
  [self _processLines];
}

- (void)_processLines {
  while (YES) {
    NSRange range =
        [_readBuffer rangeOfData:[@"\n" dataUsingEncoding:NSUTF8StringEncoding]
                         options:0
                           range:NSMakeRange(0, _readBuffer.length)];
    if (range.location == NSNotFound)
      break;

    NSData *lineData =
        [_readBuffer subdataWithRange:NSMakeRange(0, range.location)];
    [_readBuffer replaceBytesInRange:NSMakeRange(0, range.location + 1)
                           withBytes:NULL
                              length:0];

    NSString *line = [[NSString alloc] initWithData:lineData
                                           encoding:NSUTF8StringEncoding];
    if (line)
      [self _handleLine:line];
  }
}

// One JSON object per line, `t` names the type - see PROTOCOL.md §2.2. Unknown
// types and unknown keys are ignored on purpose: that is what lets the server
// add a field without every client having to be updated in step.
- (void)_handleLine:(NSString *)line {
  NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
  if (!data.length)
    return;
  id parsed = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
  if (![parsed isKindOfClass:[NSDictionary class]]) {
    FLOG(@"[TCP] Unparseable line from %@: %@", _host,
         [line substringToIndex:MIN(line.length, (NSUInteger)120)]);
    return;
  }
  NSDictionary *o = (NSDictionary *)parsed;
  NSString *type = [o objectForKey:@"t"];
  if (![type isKindOfClass:[NSString class]])
    return;

  id<TCPControlDelegate> d = self.delegate;

  // v4: the server opens the connection and says hello first.
  if ([type isEqualToString:@"hello"]) {
    NSString *name = [o objectForKey:@"name"];
    NSString *tok = [o objectForKey:@"token"];
    if ([d respondsToSelector:@selector(control:didReceiveHelloV4WithName:token:)]) {
      dispatch_async(dispatch_get_main_queue(), ^{
        [d control:self didReceiveHelloV4WithName:name token:tok];
      });
    }
    return;
  }

  // v4: the PIN the user typed into the server's UI.
  if ([type isEqualToString:@"pin"]) {
    NSString *code = [o objectForKey:@"code"];
    if ([code isKindOfClass:[NSString class]] &&
        [d respondsToSelector:@selector(control:didReceivePINCode:)]) {
      dispatch_async(dispatch_get_main_queue(), ^{
        [d control:self didReceivePINCode:code];
      });
    }
    return;
  }

  // Defensive: v4 keeps the client pinging (as v3), but answer a ping if
  // one ever arrives anyway.
  if ([type isEqualToString:@"ping"]) {
    [self sendObject:@{@"t" : @"pong"}];
    return;
  }

  if ([type isEqualToString:@"pong"]) {
    if ([d respondsToSelector:@selector(controlDidReceivePong:)]) {
      dispatch_async(dispatch_get_main_queue(), ^{
        [d controlDidReceivePong:self];
      });
    }
    return;
  }

  if ([type isEqualToString:@"restarting"]) {
    if ([d respondsToSelector:@selector(controlDidAnnounceRestart:)]) {
      dispatch_async(dispatch_get_main_queue(), ^{
        [d controlDidAnnounceRestart:self];
      });
    }
    return;
  }

  if ([type isEqualToString:@"config"]) {
    ServerConfig cfg;
    cfg.targetFps = [[o objectForKey:@"fps"] intValue];
    cfg.bitrate = [[o objectForKey:@"bitrate"] intValue];
    cfg.width = [[o objectForKey:@"width"] intValue];
    cfg.height = [[o objectForKey:@"height"] intValue];
    cfg.udpPort = (uint16_t)[[o objectForKey:@"udpPort"] intValue];
    cfg.cap = [o objectForKey:@"cap"] ? [[o objectForKey:@"cap"] intValue] : -1;
    cfg.codec = [[o objectForKey:@"codec"] isEqualToString:@"hevc"]
                    ? VideoCodecTypeHEVC
                    : VideoCodecTypeAVC;
    dispatch_async(dispatch_get_main_queue(), ^{
      [d control:self didReceiveConfig:cfg];
    });
    return;
  }

  if ([type isEqualToString:@"bye"]) {
    [self _handleDisconnect];
  }
}

- (void)disconnect {
  dispatch_async(_queue, ^{
    [self _disconnect];
  });
}

// Exactly one thing may close the descriptor, and once a read source exists
// that thing is its cancel handler.
//
// This used to close `_fd` directly on the "not connected" path while a
// cancelled source's handler was still queued behind it, so the same
// descriptor was closed twice. The second close is not harmless: the number
// is freed by the first one and immediately handed to whatever opens a socket
// next - which during a server restart is the reconnect, opening several -
// and closing a descriptor the system has since guarded raises EXC_GUARD and
// kills the process. Both calls happen on this queue, so it looked correctly
// serialised; what isn't serialised is the *ownership*.
//
// The path in question: the server goes away, recv() returns 0 ->
// _handleDisconnect -> _disconnect (cancels the source), then
// StreamingSession's controlDidDisconnect: -> _removeConnection: ->
// [transport disconnect] -> _disconnect again, before the cancel handler has
// had a chance to run.
- (void)_disconnect {
  BOOL was = _connected;
  _connected = NO;

  if (was && _fd >= 0) {
    // Best-effort goodbye on a socket we're about to close: no retry loop
    // here, unlike sendLine:, since we don't care whether it lands.
    const char *msg = "{\"t\":\"bye\"}\n";
    send(_fd, msg, strlen(msg), 0);
  }

  if (_readSource) {
    // Hand the descriptor back through the cancel handler, which is its owner.
    dispatch_source_cancel(_readSource);
    FUDDispatchRelease(_readSource);
    _readSource = nil;
    return;
  }

  // No source was ever created (connect failed, or is still in flight), so
  // nobody else is going to close this one.
  if (_fd >= 0) {
    close(_fd);
    _fd = -1;
  }
}

- (void)_handleDisconnect {
  BOOL was = _connected;
  [self _disconnect];
  if (was)
    [self _notifyDisconnect];
}

- (void)_notifyDisconnect {
  id<TCPControlDelegate> d = self.delegate;
  dispatch_async(dispatch_get_main_queue(), ^{
    [d controlDidDisconnect:self];
  });
}

- (void)dealloc {
  [self _disconnect];
}

@end
