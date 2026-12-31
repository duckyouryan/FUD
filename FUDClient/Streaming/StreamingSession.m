#import "StreamingSession.h"
#import "AuthManager.h"
#import "ConnectionInfo.h"
#import "FileLogger.h"
#import "FragmentAssembler.h"
#import "FrameRenderer.h"
#import "VideoDecoder.h"
#import "StreamingStats.h"
#import "TCPControlTransport.h"
#import "UDPDataTransport.h"
#import "Utils/Compat.h"
#import "Utils/SysStats.h"
#import <UIKit/UIKit.h>  // UIDevice, UIScreen
#import <sys/utsname.h>

#define HEARTBEAT_INTERVAL 5.0
#define PONG_TIMEOUT 6.0
// No decoded frames for this long while streaming = the stream stalled.
#define STALL_THRESHOLD 2.0

@interface StreamingSession () <TCPControlDelegate, UDPDataDelegate,
                                VideoDecoderDelegate>
// Defined further down; declared here because the v4 attach path sits above
// them in this file.
- (void)_startConfigTimeout;
- (void)_startHeartbeat:(NSString *)ip;
- (void)_updateConnectionState:(SessionConnectionState)state;
- (void)_evaluateUDPTarget;
@end

// Used to detect re-entrant calls onto _connectionQueue (e.g. _configTimeout's
// handler, which itself runs on _connectionQueue, calling back into code that
// wants to synchronously run on _connectionQueue). dispatch_sync-ing onto a
// queue you're already executing on is a guaranteed deadlock that libdispatch
// detects and aborts the process for ("BUG IN CLIENT OF LIBDISPATCH:
// dispatch_sync called on queue already owned by current thread") - this was
// crashing reliably whenever the 2s CONFIG timeout fired while the PIN dialog
// was still up (which needs longer than 2s to answer).
static const void *const kConnectionQueueKey = &kConnectionQueueKey;

@implementation StreamingSession {
  // Multi-connection management
  NSMutableDictionary<NSString *, ConnectionInfo *> *_connections;
  dispatch_queue_t _connectionQueue;

  // Current UDP streaming target
  NSString *_currentStreamingIP;
  uint16_t _udpPort;

  // CONFIG collection - wait for all connections to report
  NSMutableSet<NSString *> *_pendingConfigs;
  NSMutableSet<NSString *> *_receivedConfigs;
  dispatch_source_t _configTimeout;

  UDPDataTransport *_udp;
  FragmentAssembler *_assembler;
  VideoDecoder *_decoder;
  dispatch_source_t _statsTimer;
  BOOL _hasStartedStreaming;
  // Stall detection (main thread): last decoded-frame timestamp + whether
  // we've already told the delegate the stream is stalled. _stallGraceUntil
  // suppresses detection around an announced pipeline restart.
  CFAbsoluteTime _lastFrameTime;
  CFAbsoluteTime _stallGraceUntil;
  // Last PONG from any control link: distinguishes "screen is static, no
  // frames to send" (link alive) from an actual dead connection.
  CFAbsoluteTime _lastPongTime;
  BOOL _streamStalled;
  uint16_t _port;
  BOOL _userDisconnect;
  // Keyframe recovery: last drop count we reacted to, and when we last asked.
  uint32_t _lastDroppedFrames;
  CFAbsoluteTime _lastKeyframeRequest;
  // Safe-area insets in points, handed over by the view controller once it
  // has laid out. _safeAreaKnown stays NO on iOS < 11, where the OS has no
  // such notion - the server must be able to tell "no insets" from "no idea".
  UIEdgeInsets _safeAreaInsets;
  BOOL _safeAreaKnown;
  // v4: this session was accepted (the server dialled in), not connected out.
  BOOL _v4Accepted;
}

- (instancetype)init {
  self = [super init];
  if (self) {
    _renderer = [[FrameRenderer alloc] init];
    _stats = [[StreamingStats alloc] init];
    _assembler = [[FragmentAssembler alloc] init];
    _decoder = [VideoDecoder decoderForCodec:VideoCodecTypeAVC];
    _decoder.wirePrefixLength = 4;  // FUD wire: 4-byte frame length before Annex-B
    _decoder.delegate = self;
    _targetFps = 60;
    _targetBitrate = 16000000;
    _connectionState = SessionConnectionStateDisconnected;
    _userDisconnect = NO;

    // Multi-connection setup
    _connections = [NSMutableDictionary new];
    _connectionQueue =
        dispatch_queue_create("session.connections", DISPATCH_QUEUE_SERIAL);
    dispatch_queue_set_specific(_connectionQueue, kConnectionQueueKey,
                                (void *)kConnectionQueueKey, NULL);
    _currentStreamingIP = nil;
    _pendingConfigs = [NSMutableSet new];
    _receivedConfigs = [NSMutableSet new];
  }
  return self;
}

#pragma mark - v4: accepted (server-initiated) connections

// The server dialled in (PROTOCOL.md v4). The connection lands in the same
// _connections map as an outgoing one would, except no HELLO goes out - we
// wait for the server's hello, and auth runs in reverse (we show the PIN).
- (void)attachAcceptedTransport:(TCPControlTransport *)t
                       serverIP:(NSString *)ip {
  _v4Accepted = YES;
  _port = 7878;
  _userDisconnect = NO;

  t.delegate = self;
  [t startReading];  // only now: the delegate must exist before the first line parses
  dispatch_async(_connectionQueue, ^{
    // A redial from the same IP replaces the old record: disconnect its
    // transport, or the zombie link lingers next to the live one (its
    // timers die with the record's dealloc, the socket does not).
    ConnectionInfo *old = self->_connections[ip];
    if (old) {
      FLOG(@"[Session] replacing existing link for %@", ip);
      [old.transport disconnect];
      old.transport = nil;
    }
    ConnectionInfo *info = [[ConnectionInfo alloc] initWithIP:ip port:7878];
    info.transport = t;
    info.state = ConnectionStateAlive;
    info.lastPongTime = CFAbsoluteTimeGetCurrent();
    self->_connections[ip] = info;
    [self->_pendingConfigs addObject:ip];
    [self _startConfigTimeout];
    [self _startHeartbeat:ip];
  });

  dispatch_async(dispatch_get_main_queue(), ^{
    if (!self->_connected) {
      self->_connected = YES;
      [self _updateConnectionState:SessionConnectionStateConnected];
      [self.delegate sessionDidConnect:self];
    }
  });
}

// v4: the server's hello. A valid token means a previously paired server;
// otherwise we answer "pin" and show a fresh code on our screen.
- (void)control:(TCPControlTransport *)t
    didReceiveHelloV4WithName:(NSString *)name
                        token:(NSString *)token {
  AuthManager *auth = [AuthManager shared];
  FLOG(@"[Session] v4 hello from %@", name ?: @"server");

  // The device description goes over the wire, not in the mDNS TXT (which
  // carries only identity): NWBrowser does not hand browse-time TXT records
  // to third-party apps, so this is the channel that reliably delivers it.
  [t sendObject:@{ @"t" : @"device", @"device" : [self _deviceObject] }];

  // Sibling path (USB + Wi-Fi): the server opens one TCP per interface and
  // both hellos carry the SAME token. The second hello must not pop the PIN
  // card again - fast-path it when the token checks out. A stranger dialling
  // mid-stream (no token) is shown the door: its CONFIG would never arrive
  // anyway (server only configures authenticated links), and the PIN card
  // is hidden behind the stream so nobody could approve it.
  if (_authenticated) {
    if ([auth validateIssuedToken:token] || ![auth requirePIN]) {
      [t sendObject:@{ @"t" : @"auth", @"status" : @"ok",
                       @"token" : auth.issuedToken }];
      return;
    }
    if (_hasStartedStreaming) {
      FLOG(@"[Session] rejecting stranger hello while streaming");
      NSString *ip = [self _ipForTransport:t];
      if (ip) {
        dispatch_async(_connectionQueue, ^{
          [self _removeConnection:ip];
        });
      } else {
        [t disconnect];
      }
      return;
    }
    // Pre-stream second link with a wiped token (server forgot us): fall
    // through to the normal PIN flow below so it can re-pair.
  }

  // A valid token means a previously paired server. With «Требовать PIN»
  // off we accept any server and hand it the token right away, so later
  // connects take the fast token path anyway.
  if ([auth validateIssuedToken:token] || ![auth requirePIN]) {
    [t sendObject:@{ @"t" : @"auth", @"status" : @"ok",
                     @"token" : auth.issuedToken }];
    _authenticated = YES;
    [self.delegate session:self didAuthenticate:YES];
    return;
  }
  // The PIN lives in AuthManager, not in this session: a re-dial replaces
  // the session object, and a fresh random code here used to swap the PIN on
  // the screen under the user still typing the previous one.
  NSString *pin = auth.pendingPIN;
  [t sendObject:@{ @"t" : @"auth", @"status" : @"pin" }];
  if ([self.delegate respondsToSelector:@selector(session:shouldDisplayPIN:)]) {
    [self.delegate session:self shouldDisplayPIN:pin];
  }
}

// v4: the PIN the user typed into the server UI.
- (void)control:(TCPControlTransport *)t didReceivePINCode:(NSString *)code {
  AuthManager *auth = [AuthManager shared];
  if (auth.pendingPIN && [code isEqualToString:auth.pendingPIN]) {
    [auth clearPendingPIN];
    [t sendObject:@{ @"t" : @"auth", @"status" : @"ok",
                     @"token" : auth.issuedToken }];
    _authenticated = YES;
    [self.delegate session:self didAuthenticate:YES];
  } else {
    // Keep the link up and stay quiet towards the UI: the user mistyped on
    // the server side, where the retry also lives. Tearing the session down
    // here would kill the very link the retry arrives on.
    [t sendObject:@{ @"t" : @"auth", @"status" : @"fail",
                     @"reason" : @"Invalid PIN" }];
  }
}

#pragma mark - Connection lifecycle (v4: single accepted link)

- (BOOL)isAcceptedSession { return _v4Accepted; }

- (void)_removeConnection:(NSString *)ip {
  ConnectionInfo *info = _connections[ip];
  if (!info) {
    return;
  }

  // Stop timers
  if (info.heartbeatTimer) {
    dispatch_source_cancel(info.heartbeatTimer);
    FUDDispatchRelease(info.heartbeatTimer);
    info.heartbeatTimer = nil;
  }
  if (info.pongTimeoutTimer) {
    dispatch_source_cancel(info.pongTimeoutTimer);
    FUDDispatchRelease(info.pongTimeoutTimer);
    info.pongTimeoutTimer = nil;
  }

  // Disconnect transport
  [info.transport disconnect];
  info.transport = nil;

  [_connections removeObjectForKey:ip];
  // Forget its CONFIG too, so a re-added link goes through CONFIG
  // collection again instead of looking "already received".
  [_receivedConfigs removeObject:ip];
  [_pendingConfigs removeObject:ip];

  // If this was streaming target, switch to another
  if ([ip isEqualToString:_currentStreamingIP]) {
    _currentStreamingIP = nil;
    [self _evaluateUDPTarget];
  }
  // If that was the last link, the session is over: v4 has no reconnect
  // path of its own - the server dials back in when it wants us.
  if (_connections.count == 0 && !_userDisconnect) {
    [self _evaluateUDPTarget];
  }
}

- (void)_startConfigTimeout {
  if (_configTimeout) {
    dispatch_source_cancel(_configTimeout);
    FUDDispatchRelease(_configTimeout);
  }

  _configTimeout = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                          _connectionQueue);
  dispatch_source_set_timer(_configTimeout,
                            dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC),
                            DISPATCH_TIME_FOREVER, 0);

  __weak typeof(self) weakSelf = self;
  dispatch_source_set_event_handler(_configTimeout, ^{
    typeof(self) strongSelf = weakSelf;
    if (!strongSelf)
      return;

    FLOG(@"[Session] CONFIG timeout - received %lu/%lu configs",
         (unsigned long)strongSelf->_receivedConfigs.count,
         (unsigned long)strongSelf->_pendingConfigs.count);

    [strongSelf _finalizeUDPSelection];
  });
  dispatch_resume(_configTimeout);
}

- (void)_stopConfigTimeout {
  if (_configTimeout) {
    dispatch_source_cancel(_configTimeout);
    FUDDispatchRelease(_configTimeout);
    _configTimeout = nil;
  }
}

// Safe replacement for dispatch_sync(_connectionQueue, block): runs block
// directly if we're already on _connectionQueue, otherwise dispatch_syncs
// onto it. See the comment on kConnectionQueueKey for why this matters.
- (void)_syncOnConnectionQueue:(void (^)(void))block {
  if (dispatch_get_specific(kConnectionQueueKey)) {
    block();
  } else {
    dispatch_sync(_connectionQueue, block);
  }
}

- (void)_finalizeUDPSelection {
  [self _syncOnConnectionQueue:^{
    [self _finalizeUDPSelectionInternal];
  }];
}

- (void)_finalizeUDPSelectionInternal {
  [self _stopConfigTimeout];

  if (_udp || _currentStreamingIP) {
    FLOG(@"[Session] UDP already created or in progress, skipping selection");
    return;
  }

  // Find best alive connection that sent CONFIG
  ConnectionInfo *bestConnection = nil;
  NSString *targetIP = nil;

  FLOG(@"[Session] _finalizeUDPSelection: scanning %lu received configs",
       (unsigned long)_receivedConfigs.count);

  for (NSString *ip in _receivedConfigs) {
    ConnectionInfo *info = _connections[ip];
    FLOG(@"[Session]   checking %@: info=%@ state=%ld priority=%ld", ip,
         info ? @"exists" : @"nil", info ? (long)info.state : -1,
         info ? (long)info.priority : -1);

    if (!info || info.state != ConnectionStateAlive) {
      FLOG(@"[Session]   -> skipped (not alive)");
      continue;
    }

    if (!bestConnection || info.priority < bestConnection.priority) {
      bestConnection = info;
      FLOG(@"[Session]   -> NEW BEST: %@ (priority %ld)", ip,
           (long)info.priority);
    }
  }

  if (bestConnection) {
    targetIP = [bestConnection.ipAddress copy];
    // Set _currentStreamingIP here to prevent race with controlDidDisconnect
    FLOG(@"[Session] Setting _currentStreamingIP to %@", targetIP);
    _currentStreamingIP = targetIP;
    FLOG(@"[Session] _currentStreamingIP set, value=%@", _currentStreamingIP);
  }

  FLOG(@"[Session] Best connection: %@ (priority %ld), _udpPort=%d",
       targetIP ?: @"nil", bestConnection ? (long)bestConnection.priority : -1,
       _udpPort);

  if (targetIP && _udpPort > 0) {
    FLOG(@"[Session] Selected %@ (priority %ld) for UDP", targetIP,
         (long)bestConnection.priority);

    // Create + start entirely on _connectionQueue: every _udp mutation
    // happens on this queue now (see _switchUDPToIP/_stopUDP/disconnect),
    // hopping to main here just widened the race window.
    _udp =
        [[UDPDataTransport alloc] initWithHost:targetIP
                                          port:_udpPort
                                    deviceUUID:[AuthManager shared].deviceUUID];
    _udp.delegate = self;
    [_udp start];

    dispatch_async(dispatch_get_main_queue(), ^{
      [self _startStatsTimer];
    });
  } else {
    FLOG(@"[Session] No valid connection for UDP (target=%@, port=%d)",
         targetIP, _udpPort);
  }
}

- (void)_startHeartbeat:(NSString *)ip {
  ConnectionInfo *info = _connections[ip];
  if (!info || info.heartbeatTimer) {
    return;
  }

  info.lastPongTime = CFAbsoluteTimeGetCurrent();

  // Heartbeat timer - send PING every 5 seconds
  info.heartbeatTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                               _connectionQueue);
  dispatch_source_set_timer(
      info.heartbeatTimer,
      dispatch_time(DISPATCH_TIME_NOW,
                    (int64_t)(HEARTBEAT_INTERVAL * NSEC_PER_SEC)),
      (uint64_t)(HEARTBEAT_INTERVAL * NSEC_PER_SEC), 100 * NSEC_PER_MSEC);

  __weak typeof(self) weakSelf = self;
  dispatch_source_set_event_handler(info.heartbeatTimer, ^{
    typeof(self) strongSelf = weakSelf;
    if (!strongSelf)
      return;
    [strongSelf _sendPing:ip];
  });
  dispatch_resume(info.heartbeatTimer);

  FLOG(@"[Session] Started heartbeat for %@", ip);
}

- (void)_sendPing:(NSString *)ip {
  ConnectionInfo *info = _connections[ip];
  if (!info || !info.transport.isConnected) {
    return;
  }

  [info.transport sendObject:@{@"t" : @"ping"}];

  // Don't recreate an already-pending timeout: PING fires every 5s but the
  // timeout is 10s, so cancelling+recreating it on every PING meant it
  // could never expire - a silently dead link (send() "succeeding" into a
  // gone interface) was never detected and UDP never failed over. The
  // timer is cancelled+nil'd in _handlePongReceived, so while PONGs keep
  // coming a fresh one is armed here each time.
  if (info.pongTimeoutTimer) {
    return;
  }

  info.pongTimeoutTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0,
                                                 0, _connectionQueue);
  dispatch_source_set_timer(
      info.pongTimeoutTimer,
      dispatch_time(DISPATCH_TIME_NOW, (int64_t)(PONG_TIMEOUT * NSEC_PER_SEC)),
      DISPATCH_TIME_FOREVER, 0);

  __weak typeof(self) weakSelf = self;
  dispatch_source_set_event_handler(info.pongTimeoutTimer, ^{
    typeof(self) strongSelf = weakSelf;
    if (!strongSelf)
      return;
    [strongSelf _handlePongTimeout:ip];
  });
  dispatch_resume(info.pongTimeoutTimer);
}

- (void)_handlePongReceived:(NSString *)ip {
  _lastPongTime = CFAbsoluteTimeGetCurrent();
  dispatch_async(_connectionQueue, ^{
    ConnectionInfo *info = self->_connections[ip];
    if (!info) {
      return;
    }

    info.lastPongTime = CFAbsoluteTimeGetCurrent();

    // Cancel timeout timer
    if (info.pongTimeoutTimer) {
      dispatch_source_cancel(info.pongTimeoutTimer);
      FUDDispatchRelease(info.pongTimeoutTimer);
      info.pongTimeoutTimer = nil;
    }

    // Mark as alive if it was dead or connecting
    if (info.state != ConnectionStateAlive) {
      FLOG(@"[Session] %@ is now ALIVE", ip);
      info.state = ConnectionStateAlive;
      // DON'T evaluate UDP here - let CONFIG collection handle it
    }
  });
}

- (void)_handlePongTimeout:(NSString *)ip {
  ConnectionInfo *info = _connections[ip];
  if (!info) {
    return;
  }

  if (info.state == ConnectionStateAlive) {
    FLOG(@"[Session] %@ is now DEAD (no PONG), removing to allow re-add", ip);
    // Полностью убираем запись, а не просто помечаем Dead: иначе
    // updateServerIPs (ре-дискавери) никогда не пересоздаст соединение
    // для этого IP, т.к. ключ формально "уже есть" в _connections.
    // _removeConnection сам остановит таймеры, закроет transport
    // и переоценит UDP target, если это был текущий streaming IP.
    [self _removeConnection:ip];
  }
}

- (void)_evaluateUDPTarget {
  FLOG(@"[Session] _evaluateUDPTarget called, current=%@",
       _currentStreamingIP ?: @"nil");

  // Find best alive IP based on priority
  ConnectionInfo *bestConnection = nil;

  for (ConnectionInfo *info in _connections.allValues) {
    if (info.state != ConnectionStateAlive) {
      continue;
    }

    if (!bestConnection || info.priority < bestConnection.priority) {
      bestConnection = info;
    }
  }

  NSString *newTarget = bestConnection ? bestConnection.ipAddress : nil;

  // Switch UDP if target changed
  if (![newTarget isEqualToString:_currentStreamingIP]) {
    if (newTarget) {
      FLOG(@"[Session] Switching UDP stream to %@ (priority %ld)", newTarget,
           (long)bestConnection.priority);
      [self _switchUDPToIP:newTarget];
    } else {
      FLOG(@"[Session] No alive connections, stopping UDP");
      [self _stopUDP];

      // v4: the one link is gone and there is nothing to reconnect TO -
      // the server dials in again when it wants us.
      dispatch_async(dispatch_get_main_queue(), ^{
        self->_connected = NO;
        self->_streaming = NO;
        [self _updateConnectionState:SessionConnectionStateDisconnected];
        [self.delegate sessionDidDisconnect:self];
      });
    }
  }
}

- (void)_switchUDPToIP:(NSString *)ip {
  FLOG(@"[Session] _switchUDPToIP called: from %@ to %@",
       _currentStreamingIP ?: @"nil", ip);
  _currentStreamingIP = ip;

  // Get UDP port from stored config
  uint16_t udpPort = _udpPort;
  if (udpPort == 0 && _udp) {
    udpPort = _udp.port;
  }

  if (udpPort == 0) {
    FLOG(@"[Session] Cannot switch UDP: no port available");
    return;
  }

  // Runs on _connectionQueue (callers are on it). Detach the old
  // transport's delegate *before* stopping it: its receive queue keeps
  // draining packets for a moment, and two transports feeding
  // udpTransport:didReceiveData: concurrently from different serial queues
  // was a crash (unsynchronized FragmentAssembler/Stats access).
  if (_udp) {
    _udp.delegate = nil;
    [_udp stop];
  }

  _udp = [[UDPDataTransport alloc] initWithHost:ip
                                           port:udpPort
                                     deviceUUID:[AuthManager shared].deviceUUID];
  _udp.delegate = self;
  [_udp start];

  // Re-point log forwarding at the IP we now stream over - after a
  // failover the old IP is dead and every FLOG line was silently lost,
  // which is exactly when the logs matter most.
  FLOGSetServer(ip);
}

- (void)_stopUDP {
  if (_udp) {
    _udp.delegate = nil;
    [_udp stop];
    _udp = nil;
  }
  _currentStreamingIP = nil;
}

- (NSString *)currentStreamingIP {
  return _currentStreamingIP;
}

#pragma mark - Disconnect

- (void)disconnect {
  _userDisconnect = YES;
  [self _stopStatsTimer];
  [self _stopConfigTimeout];

  // Disconnect all multi-connections. Synchronous on purpose: callers
  // (e.g. the UI, right after calling disconnect) commonly drop their
  // last strong reference to this session immediately afterwards. If this
  // were dispatch_async, that pending block would become the only thing
  // keeping the instance alive until it runs on _connectionQueue - which
  // meant dealloc ran on a background thread, from inside a block that
  // itself captured self. See the comment in -dealloc for why that's
  // dangerous.
  [self _syncOnConnectionQueue:^{
    // _udp is owned by _connectionQueue - stop it here, not on the caller
    // thread, and detach its delegate first so no late packet delivery
    // races the resets below.
    [self _stopUDP];
    NSArray *ips = [self->_connections.allKeys copy];
    for (NSString *ip in ips) {
      [self _removeConnection:ip];
    }
  }];

  [_decoder reset];
  @synchronized(_assembler) {
    [_assembler reset];
  }
  [_renderer reset];
  [_stats reset];
  _connected = NO;
  _streaming = NO;
  _authenticated = NO;
  _hasStartedStreaming = NO;
  _currentStreamingIP = nil;
  [_pendingConfigs removeAllObjects];
  [_receivedConfigs removeAllObjects];
  [self _updateConnectionState:SessionConnectionStateDisconnected];
}

- (void)_updateConnectionState:(SessionConnectionState)newState {
  if (_connectionState != newState) {
    _connectionState = newState;
    if ([self.delegate respondsToSelector:@selector(session:
                                              didChangeConnectionState:)]) {
      [self.delegate session:self didChangeConnectionState:newState];
    }
  }
}

// Everything the server is told about this device (PROTOCOL.md §3). Nothing
// here is a guess: the server used to look the panel up in a table of Apple
// models because it couldn't trust what the client measured - now the client
// measures what it can and says plainly when it can't.
//
// All screen sizes go out in LANDSCAPE, long edge first, because that is the
// orientation this app displays in.
//
// Class-level: the v4 announcer needs the description before any session
// exists, with no known safe area (absent = "can't say", per the protocol).
+ (NSDictionary *)deviceObjectWithSafeArea:(UIEdgeInsets)insets
                                     known:(BOOL)known {
  UIScreen *screen = [UIScreen mainScreen];

  // nativeBounds (iOS 8.0+) is the physical panel in pixels, always expressed
  // portrait-up. bounds*scale is what the UI layer believes, and the two part
  // ways in iOS compatibility mode - a build without a launch storyboard, where
  // an iPhone XS renders as an iPhone 8. Both are reported; the server treats
  // the difference as a diagnostic.
  CGRect nb;
  CGFloat nativeScale;
  // Below iOS 8 there is no nativeBounds, but there is no compatibility mode
  // either, so bounds*scale IS the panel.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wunguarded-availability-new"
  if ([screen respondsToSelector:@selector(nativeBounds)]) {
    nb = screen.nativeBounds;
    nativeScale = screen.nativeScale > 0 ? screen.nativeScale : screen.scale;
  } else {
    nb = screen.bounds;
    nativeScale = screen.scale;
    nb.size.width *= nativeScale;   // bounds are points; report pixels
    nb.size.height *= nativeScale;
  }
#pragma clang diagnostic pop
  int pxLong = (int)round(MAX(nb.size.width, nb.size.height));
  int pxShort = (int)round(MIN(nb.size.width, nb.size.height));

  CGRect b = screen.bounds;
  CGFloat scale = screen.scale;
  int uiLong = (int)round(MAX(b.size.width, b.size.height) * scale);
  int uiShort = (int)round(MIN(b.size.width, b.size.height) * scale);

  int ptLong = nativeScale > 0 ? (int)round(pxLong / nativeScale) : pxLong;
  int ptShort = nativeScale > 0 ? (int)round(pxShort / nativeScale) : pxShort;

  // iOS 10.3+. Older panels are all 60 Hz anyway.
  int maxFps = 60;
  if ([screen respondsToSelector:@selector(maximumFramesPerSecond)]) {
    int reported = (int)screen.maximumFramesPerSecond;
    if (reported > 0)
      maxFps = reported;
  }

  NSMutableDictionary *screenObj = [@{
    @"pixelWidth" : @(pxLong),
    @"pixelHeight" : @(pxShort),
    @"pointWidth" : @(ptLong),
    @"pointHeight" : @(ptShort),
    @"uiPixelWidth" : @(uiLong),
    @"uiPixelHeight" : @(uiShort),
    @"scale" : @(nativeScale),
    @"maxFps" : @(maxFps),
  } mutableCopy];

  // Absent means "this OS can't tell us" (iOS < 11), which is a different
  // statement from all-zero insets - the server picks a different rule for
  // each, so never send zeros just to fill the field.
  if (known) {
    screenObj[@"safeArea"] = @{
      @"top" : @(insets.top),
      @"left" : @(insets.left),
      @"bottom" : @(insets.bottom),
      @"right" : @(insets.right),
    };
  }

  struct utsname si;
  uname(&si);
  NSString *model = [NSString stringWithCString:si.machine
                                       encoding:NSUTF8StringEncoding];
  NSString *osVersion = [UIDevice currentDevice].systemVersion;

  // The public HEVC decoder arrived in iOS 11; below that VideoToolbox has no
  // HEVC at all, hardware or not. Whether decoding is hardware-accelerated is
  // deliberately not reported - a slow software decode is the user's call.
  BOOL hevc = [osVersion floatValue] >= 11.0;

  return @{
    // uuid rides along so a server that connected by bare IP (no mDNS
    // announcement, manual add) can still learn who we are.
    @"uuid" : [AuthManager shared].deviceUUID,
    @"name" : [UIDevice currentDevice].name ?: model,
    @"platform" : @"ios",
    @"os" : osVersion ?: @"",
    @"model" : model ?: @"unknown",
    @"screen" : screenObj,
    @"decode" : @{@"avc" : @YES, @"hevc" : @(hevc)},
  };
}

- (NSDictionary *)_deviceObject {
  return [StreamingSession deviceObjectWithSafeArea:_safeAreaInsets
                                              known:_safeAreaKnown];
}

- (void)setSafeAreaInsets:(UIEdgeInsets)insets {
  _safeAreaInsets = insets;
  _safeAreaKnown = YES;
}

- (void)_startStatsTimer {
  if (_statsTimer)
    return;

  FLOG(@"[Session] Starting stats timer");

  _statsTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                       dispatch_get_main_queue());
  dispatch_source_set_timer(_statsTimer,
                            dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC),
                            NSEC_PER_SEC, 100 * NSEC_PER_MSEC);
  __weak typeof(self) ws = self;
  dispatch_source_set_event_handler(_statsTimer, ^{
    [ws _reportStats];
  });
  dispatch_resume(_statsTimer);
}

- (void)_stopStatsTimer {
  if (_statsTimer) {
    dispatch_source_cancel(_statsTimer);
    FUDDispatchRelease(_statsTimer);
    _statsTimer = nil;
  }
}

- (void)_reportStats {
  // Closes the 1s window first: fps, loss and throughput are computed here
  // rather than in the decode callback, so a stalled stream reports zeros
  // instead of freezing on its last good numbers. The decoder's own load for
  // the same window comes with it.
  [_stats tickWithDecoderLoad:[_decoder takeLoadSnapshot]];
  [self.delegate session:self didUpdateStats:_stats];
  [self _checkStreamHealth];

  // Debug logging
  static NSInteger reportCounter = 0;
  if (reportCounter++ % 60 == 0) { // Log every 60 seconds
    FLOG(@"[Session] _reportStats called: fps=%d loss=%.1f%% decode=%.1fms "
         @"total=%.1fms",
         _stats.fps, _stats.packetLossRate * 100, _stats.avgDecodeMs,
         _stats.avgTotalMs);
  }

  // Process telemetry every 5s: CPU (fraction of all cores) and resident RAM.
  if (reportCounter % 5 == 0) {
    double cpu = -1;
    uint64_t ram = 0;
    FUDSysStatsSample(&cpu, &ram);
    if (cpu >= 0) {
      FLOG(@"[Sys] cpu %.0f%% (of 2 cores), ram %.1f MB", cpu * 100.0,
           ram / 1048576.0);
    }
  }

  if (_udp) {
    ClientStatsPacket p;
    p.fps = _stats.fps;
    p.lossRate = _stats.packetLossRate;
    p.netMs = _stats.avgAssemblyMs;
    p.decodeMs = _stats.avgDecodeMs;
    p.renderMs = _stats.avgRenderMs;
    p.totalMs = _stats.avgTotalMs;
    p.throughputBps = _stats.throughputBps;
    p.decoderBacklog = _stats.decoderBacklog;
    p.decoderBusyPercent = _stats.decoderBusyPercent;
    [_udp sendStats:p];

    if (reportCounter % 60 == 0) {
      FLOG(@"[Session] Sent stats to server via UDP");
    }
  } else {
    if (reportCounter % 60 == 0) {
      FLOG(@"[Session] WARNING: No UDP transport, cannot send stats");
    }
  }
}

#pragma mark - TCPControlDelegate

// v4: outgoing connects are gone, so this only ever fires for a stale
// transport callback; nothing to do.
- (void)controlDidConnect:(TCPControlTransport *)transport {
}

- (void)controlDidDisconnect:(TCPControlTransport *)transport {
  NSString *disconnectedIP = [self _ipForTransport:transport];

  if (disconnectedIP) {
    // Multi-connection mode
    dispatch_async(_connectionQueue, ^{
      ConnectionInfo *info = self->_connections[disconnectedIP];
      if (info) {
        FLOG(@"[Session] Disconnected from %@, removing to allow re-add",
             disconnectedIP);
        // См. комментарий в _handlePongTimeout: убираем запись целиком,
        // а не оставляем Dead-заглушку, иначе updateServerIPs никогда
        // не пересоздаст соединение для этого IP.
        [self _removeConnection:disconnectedIP];
      }
    });
  } else {
    // Same as above: a callback from a transport we have already forgotten.
    // This used to fall into the single-connection mode and tear down the UDP
    // transport of a perfectly healthy sibling link, then start a second,
    // parallel connection through _scheduleReconnect - which, when the session
    // had been started with connectWithServers:, dialled a nil host and
    // crashed in inet_pton.
    FLOG(@"[Session] disconnect from an unknown transport - ignoring");
  }
}

- (void)controlDidAnnounceRestart:(TCPControlTransport *)transport {
  FLOG(@"[Session] Server announced pipeline restart - grace period");
  _stallGraceUntil = CFAbsoluteTimeGetCurrent() + 8.0;
  // Restart the stall clock from the announcement, so once the grace ends
  // detection resumes from a sane baseline.
  _lastFrameTime = CFAbsoluteTimeGetCurrent();
}

- (void)controlDidReceivePong:(TCPControlTransport *)transport {
  NSString *ip = [self _ipForTransport:transport];
  if (ip) {
    [self _handlePongReceived:ip];
  }
}

- (void)control:(TCPControlTransport *)t didReceiveConfig:(ServerConfig)cfg {
  _targetFps = cfg.targetFps;
  _targetBitrate = cfg.bitrate;
  _targetCap = cfg.cap;
  _targetWidth = cfg.width;
  _targetHeight = cfg.height;
  // Server picks the codec per device (HEVC on A9+). A decoder handles exactly
  // one codec, so a change means building the other one; every sibling link
  // sends its own CONFIG, hence the equality check.
  _codec = cfg.codec;
  if (_decoder.codec != cfg.codec) {
    FLOG(@"[Session] Codec -> %@",
         cfg.codec == VideoCodecTypeHEVC ? @"HEVC" : @"AVC");
    VideoDecoder *old = _decoder;
    old.delegate = nil;
    [old reset];
    VideoDecoder *next = [VideoDecoder decoderForCodec:cfg.codec];
    next.wirePrefixLength = 4;  // FUD wire: 4-byte frame length before Annex-B
    next.delegate = self;
    _decoder = next;
  }

  NSString *senderIP = [self _ipForTransport:t];
  FLOG(@"[Session] Received CONFIG from %@ (udpPort=%d, _udp=%@)",
       senderIP ?: @"unknown", cfg.udpPort, _udp ? @"exists" : @"nil");

  // Multi-connection mode: register CONFIG receipt.
  // The existence check on _connections[senderIP] must happen on
  // _connectionQueue together with the _receivedConfigs mutation below -
  // reading it here on the main thread was another unsynchronized access
  // to the same dictionary that _addConnection:/_removeConnection: mutate
  // on _connectionQueue.
  __block BOOL isMultiConnection = NO;
  __block BOOL shouldFinalize = NO;

  [self _syncOnConnectionQueue:^{
    // _udpPort is only ever read on _connectionQueue
    // (_finalizeUDPSelectionInternal/_switchUDPToIP) - assign it here too
    // instead of on the main thread above.
    self->_udpPort = cfg.udpPort;
    if (!senderIP || !self->_connections[senderIP]) {
      return;
    }
    isMultiConnection = YES;

    [self->_receivedConfigs addObject:senderIP];

    FLOG(@"[Session] CONFIG progress: %lu/%lu received",
         (unsigned long)self->_receivedConfigs.count,
         (unsigned long)self->_pendingConfigs.count);

    // Check if all configs received
    if ([self->_receivedConfigs isEqualToSet:self->_pendingConfigs]) {
      FLOG(@"[Session] All CONFIGs received, selecting UDP target");
      shouldFinalize = YES;
    }
  }];

  if (isMultiConnection) {
    dispatch_async(_connectionQueue, ^{
      if (self->_udp) {
        // Уже стримим: новый CONFIG может означать восстановление более
        // приоритетного линка (вернувшийся провод) - переоценить таргет.
        // Важно проверять _udp ПЕРВЫМ: раньше при возврате провода этот
        // CONFIG "добирал" набор до полного, срабатывал shouldFinalize, а
        // _finalizeUDPSelection видел живой _udp и выходил, ничего не
        // переключая - возврат на провод не работал никогда.
        [self _evaluateUDPTarget];
      } else if (shouldFinalize) {
        [self _finalizeUDPSelectionInternal];
      }
    });
    return;
  }

  FLOG(@"[Session] CONFIG from a transport not in _connections - ignoring");
}

- (NSString *)_ipForTransport:(TCPControlTransport *)transport {
  // _connections is only ever mutated on _connectionQueue (see _addConnection:/
  // _removeConnection:), but this method is called from TCPControlDelegate
  // callbacks on the main thread. Reading the dictionary directly here raced
  // with those mutations (NSMutableDictionary is not thread-safe), which is
  // what caused crashes right around connect time when multiple links
  // (link-local + Wi-Fi) were being set up concurrently. Hop onto the same
  // queue for the read so it's serialized with the writes.
  __block NSString *result = nil;
  [self _syncOnConnectionQueue:^{
    for (NSString *ip in self->_connections) {
      ConnectionInfo *info = self->_connections[ip];
      if (info.transport == transport) {
        result = ip;
        break;
      }
    }
  }];
  return result;
}

- (void)udpTransport:(UDPDataTransport *)t didReceiveData:(NSData *)data {
  uint32_t fid = 0;
  CFAbsoluteTime fpt = 0;
  // Serialize against a sibling transport's receive queue (during a UDP
  // target switch two transports can briefly overlap) and against reset in
  // disconnect - FragmentAssembler itself is not thread-safe.
  NSData *frame;
  @synchronized(_assembler) {
    frame = [_assembler addPacket:data frameId:&fid firstPacketTime:&fpt];
  }
  [_stats onPacketReceived:fid size:data.length];

  static NSInteger packetCounter = 0;
  if (packetCounter++ % 300 ==
      0) { // Log every 300 packets (~10 seconds at 30fps)
    FLOG(@"[Session] Received UDP packet #%ld, frame=%u, size=%lu",
         (long)packetCounter, fid, (unsigned long)data.length);
  }

  // A dropped frame means the decoder has lost its reference and will show
  // grey until the next keyframe - up to two seconds at the default interval.
  // Ask for one instead of waiting. Rate-limited: under sustained loss this
  // would otherwise fire on every frame.
  uint32_t dropped;
  @synchronized(_assembler) {
    dropped = _assembler.droppedFrames;
  }
  if (dropped != _lastDroppedFrames) {
    _lastDroppedFrames = dropped;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (now - _lastKeyframeRequest > 0.2) {
      _lastKeyframeRequest = now;
      [self _requestKeyframe];
    }
  }

  if (!frame || frame.length < 4)
    return;
  [_stats onFrameAssembledWithFirstPacketTime:fpt];
  // The frame's own first-packet time travels with it, so end-to-end latency
  // is measured against the right frame no matter how the stages interleave.
  // The assembled buffer (4-byte wire length + Annex-B) goes to the decoder
  // as-is: it skips the prefix itself, no per-frame copy here.
  [_decoder decodeFrameData:frame firstPacketTime:fpt];
}

// Sent over the control link, not UDP: the request itself must not be the
// thing that gets lost. Goes to whichever link is currently streaming.
- (void)_requestKeyframe {
  dispatch_async(_connectionQueue, ^{
    ConnectionInfo *info = self->_currentStreamingIP
                               ? self->_connections[self->_currentStreamingIP]
                               : nil;
    if (info.transport.isConnected) {
      [info.transport sendObject:@{@"t" : @"keyframe"}];
    }
  });
}

// Runs on _reportStats' 1s tick (main thread).
- (void)_checkStreamHealth {
  if (!_hasStartedStreaming)
    return;
  CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
  // Announced quality-change restart: the gap is expected, don't show
  // "Reconnecting" (and clear it if it was already up).
  if (now < _stallGraceUntil) {
    if (_streamStalled) {
      _streamStalled = NO;
      if ([self.delegate
              respondsToSelector:@selector(session:didChangeStreamHealth:)]) {
        [self.delegate session:self didChangeStreamHealth:YES];
      }
    }
    return;
  }
   BOOL frameStalled = now - _lastFrameTime > STALL_THRESHOLD;
  // No frames is *normal* when the screen content is static (capture only
  // delivers changed frames) - only treat it as a problem if the control
  // link has also gone silent (no PONGs), i.e. the connection itself died.
  BOOL linkSilent = _lastPongTime > 0 &&
      now - _lastPongTime > (HEARTBEAT_INTERVAL + PONG_TIMEOUT);
  // Fast failover (cable yanked): frames stopped AND the current UDP path's
  // PONGs are overdue, but the full silence verdict above hasn't tripped
  // yet (it waits 11s). Jump to the best surviving path now - typically
  // Wi-Fi - instead of holding frozen video. A static screen never takes
  // this branch: its PONGs stay fresh, so frameStalled alone switches
  // nothing. Runs where _connections lives.
  if (frameStalled && !linkSilent) {
    dispatch_async(_connectionQueue, ^{
      ConnectionInfo *cur = self->_currentStreamingIP
                                ? self->_connections[self->_currentStreamingIP]
                                : nil;
      if (cur &&
          CFAbsoluteTimeGetCurrent() - cur.lastPongTime > HEARTBEAT_INTERVAL) {
        FLOG(@"[Session] stall + stale PONG on %@, fast-failing over",
             self->_currentStreamingIP);
        [self _evaluateUDPTarget];
      }
    });
  }
  BOOL stalled = frameStalled && linkSilent;
  if (stalled != _streamStalled) {
    _streamStalled = stalled;
    FLOG(@"[Session] Stream health changed: %@",
         stalled ? @"STALLED" : @"healthy");
    if ([self.delegate
            respondsToSelector:@selector(session:didChangeStreamHealth:)]) {
      [self.delegate session:self didChangeStreamHealth:!stalled];
    }
  }
  // While frames aren't flowing (dead path OR just a static screen), keep
  // re-announcing our UDP endpoint: heals a lost UDP_HELLO or a stale UDP
  // target on the server, and doubles as a NAT keepalive. Cheap - one tiny
  // packet per second. (_udp is owned by _connectionQueue.)
  if (frameStalled) {
    dispatch_async(_connectionQueue, ^{
      [self->_udp resendHello];
    });
  }
}

// Called on the VideoToolbox decode callback thread (no main-queue hop -
// AVSampleBufferDisplayLayer enqueue is thread-safe; see VideoDecoder).
// Only the one-time "streaming started" UI notification goes to main.
- (void)decoder:(VideoDecoder *)decoder
    didDecodePixelBuffer:(CVPixelBufferRef)pb
                  timing:(VideoFrameTiming)timing {
  _lastFrameTime = CFAbsoluteTimeGetCurrent();
  [_stats onFrameDecodedWithTiming:timing];
  CFAbsoluteTime decodeEnd = CFAbsoluteTimeGetCurrent();
  [_renderer displayPixelBuffer:pb];
  [_stats onFrameRenderedWithTiming:timing decodeEnd:decodeEnd];
  if (!_hasStartedStreaming) {
    dispatch_async(dispatch_get_main_queue(), ^{
      if (self->_hasStartedStreaming)
        return;
      self->_hasStartedStreaming = YES;
      self->_streaming = YES;
      FLOG(@"[Session] First frame rendered, streaming started!");
      [self.delegate session:self
          didStartStreamingWithSize:self->_renderer.resolution];
    });
  }
}

- (void)decoder:(VideoDecoder *)d didChangeResolution:(CGSize)s {
}
- (void)decoderDidReceiveKeyframe:(VideoDecoder *)d {
  [_renderer flush];
}

// The decoder's input queue outgrew 3 frames and it is dropping deltas until
// the next IDR. Same rate limit as the loss-driven requests; the two paths
// share the budget so a lossy AND slow stretch can't hammer the encoder.
- (void)decoderNeedsKeyframe:(VideoDecoder *)d {
  CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
  if (now - _lastKeyframeRequest < 0.2)
    return;
  _lastKeyframeRequest = now;
  [self _requestKeyframe];
}
- (void)dealloc {
  // Do NOT call -disconnect here. It (and _removeConnection:/
  // _evaluateUDPTarget, which it calls) capture self in dispatch blocks
  // and can invoke delegate methods. Forming a new strong reference to
  // self while dealloc is already running is undefined behavior in ARC -
  // it was the cause of intermittent crashes right after a quick
  // connect/disconnect/reconnect (the delegate is still set at this
  // point, and disconnect used to reschedule teardown onto
  // _connectionQueue from inside dealloc itself, which could resurrect a
  // half-freed instance).
  //
  // Everything below touches ivars/other objects directly and never
  // messages self, so it can't run into that.
  if (_statsTimer) {
    dispatch_source_cancel(_statsTimer);
    FUDDispatchRelease(_statsTimer);
  }
  if (_configTimeout) {
    dispatch_source_cancel(_configTimeout);
    FUDDispatchRelease(_configTimeout);
  }
  [_udp stop];
  for (ConnectionInfo *info in _connections.allValues) {
    if (info.heartbeatTimer) {
      dispatch_source_cancel(info.heartbeatTimer);
      FUDDispatchRelease(info.heartbeatTimer);
    }
    if (info.pongTimeoutTimer) {
      dispatch_source_cancel(info.pongTimeoutTimer);
      FUDDispatchRelease(info.pongTimeoutTimer);
    }
    [info.transport disconnect];
  }
}

@end
