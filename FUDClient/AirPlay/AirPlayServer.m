#import "AirPlayServer.h"
#import "Auth/AuthManager.h"
#import <UIKit/UIKit.h>
#import <sys/utsname.h>
#import <arpa/inet.h>
#import <unistd.h>

// Debug logging
#import "FileLogger.h"
#import "SysStats.h"
// Off by default. "if (0)" keeps the arguments compiled and "used".
#define DLOG(fmt, ...) do { if (0) FLOG(@"[%s] " fmt, __FUNCTION__, ##__VA_ARGS__); } while (0)

static void raop_log_forward_cb(void *cls, int level, const char *msg) {
    FLOG(@"[raop:%d] %s", level, msg ? msg : "(null)");
}

// UxPlay C headers
#import "lib/raop.h"
#import "lib/dnssd.h"
#import "lib/logger.h"

@implementation AirPlayServer {
    raop_t *_raop;
    dnssd_t *_dnssd;
    logger_t *_logger;
    NSNetService *_netService;
    dispatch_queue_t _queue;
    void (^_stopCompletion)(void);
}

// The C stack keeps firing callbacks while it winds down; `cls` (a __bridge
// pointer to the server) can already be freed by then, so every callback
// resolves the server through this weak slot instead of trusting `cls`.
static __weak AirPlayServer *weakActiveServer;

- (instancetype)initWithName:(NSString *)name {
    self = [super init];
    if (self) {
        _deviceName = name ?: [[UIDevice currentDevice] name];
        _state = AirPlayServerStateStopped;
        _queue = dispatch_queue_create("com.airplay.server", DISPATCH_QUEUE_SERIAL);
        weakActiveServer = self;
    }
    return self;
}

- (void)dealloc {
    // Tear down C resources directly: dispatching an async block that captures
    // self here would outlive the object and crash when the block is released.
    if (_dnssd) {
        dnssd_unregister_raop(_dnssd);
        dnssd_unregister_airplay(_dnssd);
        dnssd_destroy(_dnssd);
        _dnssd = NULL;
    }
    if (_raop) {
        raop_stop_httpd(_raop);
        raop_destroy(_raop);
        _raop = NULL;
    }
    if (_logger) {
        logger_destroy(_logger);
        _logger = NULL;
    }
}

// RAOP callbacks - all callbacks must be thread-safe and dispatch to main queue
static NSInteger _activeConnections = 0;
static volatile int videoGeneration;  // bumped to discard queued frames

static void conn_init_cb(void *cls) {
    // weakActiveServer, not `cls`: the C stack can outlive the server object,
    // and a block that runs after dealloc dereferences a dangling pointer
    // (this was the 0x8badf00d-style main-thread SIGSEGV on conn teardown).
    AirPlayServer *server = weakActiveServer;
    dispatch_async(dispatch_get_main_queue(), ^{
        FLOG(@"[AirPlay] Client connection initialized");
        _activeConnections++;
        if (_activeConnections == 1 && server && server.delegate && [server.delegate respondsToSelector:@selector(airPlayServer:clientDidConnect:)]) {
            [server.delegate airPlayServer:server clientDidConnect:@"AirPlay Client"];
        }
    });
}

static void conn_destroy_cb(void *cls) {
    AirPlayServer *server = weakActiveServer;  // never `cls`, see conn_init_cb
    dispatch_async(dispatch_get_main_queue(), ^{
        FLOG(@"[AirPlay] Client connection destroyed");
        _activeConnections--;
        if (_activeConnections < 0) {
            _activeConnections = 0;
        }
        if (_activeConnections == 0) {
            videoGeneration++;
        }
        if (_activeConnections == 0 && server && server.delegate && [server.delegate respondsToSelector:@selector(airPlayServer:clientDidDisconnect:)]) {
            [server.delegate airPlayServer:server clientDidDisconnect:@"AirPlay Client"];
        }
    });
}

// The RTSP listen sockets died and the httpd thread exited (fired from that
// thread, after all connections were torn down). The state machine rebuilds
// the server; forwarding through the weak slot like every other callback.
static void listener_died_cb(void *cls) {
    AirPlayServer *server = weakActiveServer;  // never `cls`, see conn_init_cb
    dispatch_async(dispatch_get_main_queue(), ^{
        if (server && server.delegate &&
            [server.delegate respondsToSelector:@selector(airPlayServerListenerDidDie:)]) {
            [server.delegate airPlayServerListenerDidDie:server];
        }
    });
}

static int statVideoFrames, statAudioPackets;
static double statMaxArrivalGap, statMaxSourceGap;

static void start_stats_timer(void) {
    static dispatch_source_t timer;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
            dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_HIGH, 0));
        dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC),
                                  NSEC_PER_SEC, NSEC_PER_SEC / 10);
        dispatch_source_set_event_handler(timer, ^{
            double cpu = 0;
            uint64_t resident = 0;
            FUDSysStatsSample(&cpu, &resident);
            static int lastAudio;
            int video = __sync_lock_test_and_set(&statVideoFrames, 0);
            int audio = __sync_lock_test_and_set(&statAudioPackets, 0);
            FLOG(@"[Stats] mem %.1f MB, cpu %.2f, video %d (gap %.0f ms, source %.0f ms), audio %d",
                 resident / 1048576.0, cpu,
                 video, statMaxArrivalGap * 1000,
                 statMaxSourceGap * 1000, audio);
            static int reports;
            if (resident > 50 * 1024 * 1024 && reports < 6) {
                reports++;
                FLOG(@"%@", FUDThreadReport());
                FLOGFlush("memory spike");
            }
            if (lastAudio && !audio && video) {
                FLOGFlush("audio lost");
            } else if (statMaxArrivalGap > 1 && statMaxSourceGap < 0.2) {
                FLOGFlush("video stall");
            }
            lastAudio = audio;
            statMaxArrivalGap = 0;
            statMaxSourceGap = 0;
        });
        dispatch_resume(timer);
    });
}

// Frames are released on the sender's timeline, kVideoDelay behind it, so that
// network jitter does not reach the screen. Matches the audio prebuffer.
static const double kVideoDelay = 0.05;

static void deliver_video_paced(AirPlayServer *server, NSData *videoData, uint64_t remoteTime) {
    static dispatch_queue_t pacer;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        pacer = dispatch_queue_create("com.airplay.videopacer", DISPATCH_QUEUE_SERIAL);
    });

    static double offset;
    static BOOL haveOffset;
    double sourceTime = remoteTime / 1e9;
    double sample = CFAbsoluteTimeGetCurrent() - sourceTime;
    if (!haveOffset || sample < offset || sample - offset > 2.0) {
        offset = sample;
        haveOffset = YES;
    } else {
        offset += 0.0001;  // follow clock drift
    }
    double due = sourceTime + offset + kVideoDelay;
    int generation = videoGeneration;

    dispatch_async(pacer, ^{
        double wait = due - CFAbsoluteTimeGetCurrent();
        if (wait > 0 && generation == videoGeneration) {
            usleep((useconds_t)(MIN(wait, kVideoDelay) * 1e6));
        }
        if (generation == videoGeneration && server.delegate) {
            [server.delegate airPlayServer:server didReceiveVideoData:videoData];
        }
    });
}

static void video_process_cb(void *cls, raop_ntp_t *ntp, video_decode_struct *data) {
    if (!data || data->data_len == 0) return;

    @autoreleasepool {
        start_stats_timer();
        static CFAbsoluteTime lastArrival;
        static uint64_t lastSource;
        CFAbsoluteTime arrival = CFAbsoluteTimeGetCurrent();
        if (lastArrival) {
            statMaxArrivalGap = MAX(statMaxArrivalGap, arrival - lastArrival);
        }
        if (lastSource && data->ntp_time_remote > lastSource) {
            statMaxSourceGap = MAX(statMaxSourceGap, (data->ntp_time_remote - lastSource) / 1e9);
        }
        lastArrival = arrival;
        lastSource = data->ntp_time_remote;
        __sync_fetch_and_add(&statVideoFrames, 1);

        static int video_frame_count = 0;
        video_frame_count++;
        if (video_frame_count % 100 == 1) {
            DLOG("video_process: frame #%d, %llu bytes", video_frame_count, (unsigned long long)data->data_len);
        }

        NSData *videoData = [NSData dataWithBytes:data->data length:data->data_len];
        // NOT `cls`: after a stop the C stack can still be draining callbacks,
        // and the pointer it holds is already freed. The weak slot reads as nil
        // then, and the frame is simply dropped.
        AirPlayServer *server = weakActiveServer;
        // Frames must begin with an Annex-B start code; the decoder drops them
        // silently otherwise. Dump the head of any that doesn't (rate-limited).
        if (video_frame_count % 200 == 1 && videoData.length > 4) {
            const uint8_t *b = videoData.bytes;
            BOOL sc = (b[0] == 0 && b[1] == 0 && b[2] == 1) ||
                      (b[0] == 0 && b[1] == 0 && b[2] == 0 && b[3] == 1);
            if (!sc) {
                NSMutableString *hex = [NSMutableString new];
                for (NSUInteger i = 0; i < MIN(videoData.length, 48); i++)
                    [hex appendFormat:@"%02x ", b[i]];
                DLOG("video_process frame #%d without start code: %@", video_frame_count, hex);
            }
        }
        if (server && server.delegate) {
            deliver_video_paced(server, videoData, data->ntp_time_remote);
        }
    }
}

static void audio_process_cb(void *cls, raop_ntp_t *ntp, audio_decode_struct *data) {
    @autoreleasepool {
        if (!data || data->data_len == 0) return;

        start_stats_timer();
        __sync_fetch_and_add(&statAudioPackets, 1);

        static int audio_frame_count = 0;
        audio_frame_count++;
        if (audio_frame_count % 200 == 1) {
            DLOG("audio_process: frame #%d, ct=%d, %d bytes, rtp=%u",
                 audio_frame_count, data->ct, data->data_len, data->rtp_time);
        }

        if (data->ct != 8) {
            static BOOL unsupportedLogged = NO;
            if (!unsupportedLogged) {
                DLOG("audio_process: unsupported ct=%d (only AAC-ELD ct=8 supported)", data->ct);
                unsupportedLogged = YES;
            }
            return;
        }

        NSData *audioData = [NSData dataWithBytes:data->data length:data->data_len];
        uint32_t rtpTime = data->rtp_time;
        uint8_t ct = data->ct;
        AirPlayServer *server = weakActiveServer;  // never `cls`, see video_process_cb
        dispatch_async(dispatch_get_main_queue(), ^{
            if (server && server.delegate &&
                [server.delegate respondsToSelector:@selector(airPlayServer:didReceiveAudioData:compressionType:rtpTime:)]) {
                [server.delegate airPlayServer:server didReceiveAudioData:audioData compressionType:ct rtpTime:rtpTime];
            }
        });
    }
}

static void conn_reset_cb(void *cls, int reason) {
    dispatch_async(dispatch_get_main_queue(), ^{
        FLOG(@"[AirPlay] Connection reset, reason: %d", reason);
    });
}

static void video_reset_cb(void *cls, reset_type_t reset_type) {
    dispatch_async(dispatch_get_main_queue(), ^{
        FLOG(@"[AirPlay] Video reset, type: %d", reset_type);
    });
}

static void conn_feedback_cb(void *cls) {
    DLOG("conn_feedback");
}

static void audio_flush_cb(void *cls) {
    DLOG("audio_flush");
    AirPlayServer *server = weakActiveServer;  // never `cls`, see conn_init_cb
    dispatch_async(dispatch_get_main_queue(), ^{
        if (server && server.delegate && [server.delegate respondsToSelector:@selector(airPlayServerAudioDidFlush:)]) {
            [server.delegate airPlayServerAudioDidFlush:server];
        }
    });
}

static void video_flush_cb(void *cls) {
    DLOG("video_flush");
}

static void video_pause_cb(void *cls) {
    DLOG("video_pause");
}

static void video_resume_cb(void *cls) {
    DLOG("video_resume");
}

static double audio_set_client_volume_cb(void *cls) {
    DLOG("audio_set_client_volume");
    return 0.0;
}

static void audio_set_volume_cb(void *cls, float volume) {
    DLOG("audio_set_volume: %f", volume);
    // AirPlay volume is dB in range -30..0, -144 means mute
    float linear = 0.0f;
    if (volume > -144.0f) {
        if (volume < -30.0f) {
            volume = -30.0f;
        }
        linear = powf(10.0f, volume / 20.0f);
    }
    AirPlayServer *server = weakActiveServer;  // never `cls`, see conn_init_cb
    dispatch_async(dispatch_get_main_queue(), ^{
        if (server && server.delegate && [server.delegate respondsToSelector:@selector(airPlayServer:didSetVolume:)]) {
            [server.delegate airPlayServer:server didSetVolume:linear];
        }
    });
}

static void audio_set_metadata_cb(void *cls, const void *buffer, int buflen) {
    DLOG("audio_set_metadata: %d bytes", buflen);
}

static void audio_set_coverart_cb(void *cls, const void *buffer, int buflen) {
    DLOG("audio_set_coverart: %d bytes", buflen);
}

static void audio_stop_coverart_rendering_cb(void *cls) {
    DLOG("audio_stop_coverart_rendering");
}

static void audio_remote_control_id_cb(void *cls, const char *dacp_id, const char *active_remote_header) {
    DLOG("audio_remote_control_id: %s", dacp_id ? dacp_id : "(null)");
}

static void audio_set_progress_cb(void *cls, uint32_t *start, uint32_t *curr, uint32_t *end) {
    DLOG("audio_set_progress");
}

static void audio_get_format_cb(void *cls, unsigned char *ct, unsigned short *spf, bool *usingScreen, bool *isMedia, uint64_t *audioFormat) {
    DLOG("audio_get_format: ct=%d spf=%d usingScreen=%d isMedia=%d audioFormat=0x%llx",
         ct ? *ct : 0, spf ? *spf : 0, usingScreen ? *usingScreen : 0, isMedia ? *isMedia : 0,
         audioFormat ? (unsigned long long)*audioFormat : 0);
}

static CGSize _screenNativeSize = {0, 0};

static void video_report_size_cb(void *cls, float *width_source, float *height_source, float *width, float *height) {
    DLOG("video_report_size");
    if (width_source) {
        *width_source = (float)_screenNativeSize.width;
    }
    if (height_source) {
        *height_source = (float)_screenNativeSize.height;
    }
    if (width) {
        *width = (float)_screenNativeSize.width;
    }
    if (height) {
        *height = (float)_screenNativeSize.height;
    }
}

static void mirror_video_running_cb(void *cls, bool is_running) {
    DLOG("mirror_video_running: %d", is_running);
}

static void report_client_request_cb(void *cls, char *deviceid, char *model, char *name, bool *admit) {
    DLOG("report_client_request: device=%s model=%s name=%s",
         deviceid ? deviceid : "(null)", model ? model : "(null)", name ? name : "(null)");
    if (admit) {
        *admit = true;
    }
}

static void display_pin_cb(void *cls, char *pin) {
    DLOG("display_pin: %s", pin ? pin : "(null)");
    NSString *pinStr = pin ? [NSString stringWithUTF8String:pin] : nil;
    // weakActiveServer, not `cls`: the C stack can outlive the server.
    AirPlayServer *server = weakActiveServer;
    dispatch_async(dispatch_get_main_queue(), ^{
        DLOG("display_pin dispatch: server=%p delegate=%p responds=%d", server, server.delegate,
             server.delegate ? [server.delegate respondsToSelector:@selector(airPlayServer:shouldDisplayPIN:)] : -1);
        if (server && server.delegate &&
            [server.delegate respondsToSelector:@selector(airPlayServer:shouldDisplayPIN:)]) {
            [server.delegate airPlayServer:server shouldDisplayPIN:pinStr];
        }
    });
}

static void register_client_cb(void *cls, const char *device_id, const char *pk_str, const char *name) {
    DLOG("register_client: id=%s name=%s", device_id ? device_id : "(null)", name ? name : "(null)");
}

static bool check_register_cb(void *cls, const char *pk_str) {
    DLOG("check_register");
    return true;
}

static const char *passwd_cb(void *cls, int *len) {
    DLOG("passwd");
    // Access control here is PIN mode (pair-setup-pin, see raop_set_plist
    // "pin" in start:), never the RTSP digest: a client that passed
    // pair-verify still hits this callback at SETUP, and answering with a
    // password would 401 an already-paired Mac. uxplay treats -pin and -pw
    // as alternative modes for the same reason.
    if (len) {
        *len = 0;
    }
    return NULL;
}

static void export_dacp_cb(void *cls, const char *active_remote, const char *dacp_id) {
    DLOG("export_dacp: %s", dacp_id ? dacp_id : "(null)");
}

static int video_set_codec_cb(void *cls, video_codec_t codec) {
    DLOG("video_set_codec: %d", codec);
    return 0;
}

static void on_video_play_cb(void *cls, const char *location, const float start_position) {
    DLOG("on_video_play: %s", location ? location : "(null)");
}

static void on_video_scrub_cb(void *cls, const float position) {
    DLOG("on_video_scrub: %f", position);
}

static void on_video_rate_cb(void *cls, const float rate) {
    DLOG("on_video_rate: %f", rate);
}

static void on_video_stop_cb(void *cls) {
    DLOG("on_video_stop");
}

static void on_video_acquire_playback_info_cb(void *cls, playback_info_t *playback_info) {
    DLOG("on_video_acquire_playback_info");
    if (playback_info) {
        memset(playback_info, 0, sizeof(playback_info_t));
    }
}

static float on_video_playlist_remove_cb(void *cls) {
    DLOG("on_video_playlist_remove");
    return 0.0f;
}

- (BOOL)start:(NSError **)error {
    DLOG("[START] AirPlayServer start called");
    __block BOOL success = NO;
    __block NSError *blockError = nil;
    
    dispatch_sync(_queue, ^{
        DLOG("[START] Inside dispatch_sync");
        if (self->_state == AirPlayServerStateRunning) {
            DLOG("[START] Server already running");
            blockError = [NSError errorWithDomain:@"AirPlayServer" 
                                             code:1 
                                         userInfo:@{NSLocalizedDescriptionKey: @"Server already running"}];
            return;
        }
        
        DLOG("[START] Setting state to Starting");
        self->_state = AirPlayServerStateStarting;
        [self _notifyStateChange];
        
        DLOG("[START] Initializing logger");
        // Initialize logger
        self->_logger = logger_init();
        logger_set_level(self->_logger, LOGGER_DEBUG);
        
        DLOG("[START] Setting up RAOP callbacks");
        // Setup RAOP callbacks
        raop_callbacks_t callbacks;
        memset(&callbacks, 0, sizeof(callbacks));
        callbacks.cls = (__bridge void *)self;
        callbacks.conn_init = conn_init_cb;
        callbacks.conn_destroy = conn_destroy_cb;
        callbacks.video_process = video_process_cb;
        callbacks.audio_process = audio_process_cb;
        callbacks.conn_reset = conn_reset_cb;
        callbacks.video_reset = video_reset_cb;
        callbacks.conn_feedback = conn_feedback_cb;
        callbacks.audio_flush = audio_flush_cb;
        callbacks.video_flush = video_flush_cb;
        callbacks.video_pause = video_pause_cb;
        callbacks.video_resume = video_resume_cb;
        callbacks.audio_set_client_volume = audio_set_client_volume_cb;
        callbacks.audio_set_volume = audio_set_volume_cb;
        callbacks.audio_set_metadata = audio_set_metadata_cb;
        callbacks.audio_set_coverart = audio_set_coverart_cb;
        callbacks.audio_stop_coverart_rendering = audio_stop_coverart_rendering_cb;
        callbacks.audio_remote_control_id = audio_remote_control_id_cb;
        callbacks.audio_set_progress = audio_set_progress_cb;
        callbacks.audio_get_format = audio_get_format_cb;
        callbacks.video_report_size = video_report_size_cb;
        callbacks.mirror_video_running = mirror_video_running_cb;
        callbacks.report_client_request = report_client_request_cb;
        callbacks.display_pin = display_pin_cb;
        callbacks.register_client = register_client_cb;
        callbacks.check_register = check_register_cb;
        callbacks.passwd = passwd_cb;
        callbacks.export_dacp = export_dacp_cb;
        callbacks.video_set_codec = video_set_codec_cb;
        callbacks.on_video_play = on_video_play_cb;
        callbacks.on_video_scrub = on_video_scrub_cb;
        callbacks.on_video_rate = on_video_rate_cb;
        callbacks.on_video_stop = on_video_stop_cb;
        callbacks.on_video_acquire_playback_info = on_video_acquire_playback_info_cb;
        callbacks.on_video_playlist_remove = on_video_playlist_remove_cb;
        callbacks.listener_died = listener_died_cb;
        
        DLOG("[START] Calling raop_init");
        // Initialize RAOP
        self->_raop = raop_init(&callbacks);
        DLOG("[START] raop_init returned: %p", self->_raop);
        if (!self->_raop) {
            DLOG("[START] raop_init failed - NULL returned");
            blockError = [NSError errorWithDomain:@"AirPlayServer" 
                                             code:2 
                                         userInfo:@{NSLocalizedDescriptionKey: @"Failed to initialize RAOP"}];
            self->_state = AirPlayServerStateError;
            [self _notifyStateChange];
            return;
        }

        // Advertise the real screen resolution so clients stream at native size.
        // Always landscape: mirroring clients expect width >= height.
        // nativeBounds is iOS 8+; below that bounds*scale IS the panel.
        UIScreen *screen = [UIScreen mainScreen];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wunguarded-availability-new"
        if ([screen respondsToSelector:@selector(nativeBounds)]) {
            _screenNativeSize = screen.nativeBounds.size;
        } else {
            CGRect b = screen.bounds;
            CGFloat s = screen.scale;
            _screenNativeSize = CGSizeMake(b.size.width * s, b.size.height * s);
        }
#pragma clang diagnostic pop
        if (_screenNativeSize.height > _screenNativeSize.width) {
            _screenNativeSize = CGSizeMake(_screenNativeSize.height, _screenNativeSize.width);
        }
        DLOG("[START] Native screen size: %.0fx%.0f", _screenNativeSize.width, _screenNativeSize.height);
        raop_set_plist(self->_raop, "width", (int)_screenNativeSize.width);
        raop_set_plist(self->_raop, "height", (int)_screenNativeSize.height);

        // «Требовать PIN» on: modern macOS authenticates mirroring via
        // pair-setup-pin (SRP) against raop->pin, not the RTSP digest. Feed
        // it our onscreen PIN; +10000 marks it fixed so the stack does not
        // swap in a random one (uxplay -pin does the same).
        BOOL pinRequired = [[AuthManager shared] requirePIN];
        if (pinRequired) {
            int pin = (int)[[AuthManager shared].airPlayPIN integerValue];
            raop_set_plist(self->_raop, "pin", pin + 10000);
        }

        DLOG("[START] Getting MAC address");
        // Get MAC address for device ID
        NSString *macAddress = [self _getMacAddress];
        DLOG("[START] MAC address: %s", macAddress ? [macAddress UTF8String] : "NULL");
        if (!macAddress || macAddress.length == 0) {
            DLOG("[START] Failed to get MAC address");
            blockError = [NSError errorWithDomain:@"AirPlayServer" 
                                             code:2 
                                         userInfo:@{NSLocalizedDescriptionKey: @"Failed to generate MAC address"}];
            self->_state = AirPlayServerStateError;
            [self _notifyStateChange];
            return;
        }
        
        DLOG("[START] Preparing device strings");
        // Initialize device ID
        if (!self->_deviceName || self->_deviceName.length == 0) {
            self->_deviceName = [[UIDevice currentDevice] name] ?: @"AirPlay Receiver";
        }
        
        DLOG("[START] Copying C strings to buffers");
        // Copy C strings to local buffers to prevent premature deallocation
        // UTF8String returns autoreleased buffer which might be freed before dnssd_init
        char deviceNameBuf[256];
        char hwAddrBuf[32];
        
        const char *deviceNameTmp = [self->_deviceName UTF8String];
        const char *hwAddrTmp = [macAddress UTF8String];
        
        if (!deviceNameTmp || !hwAddrTmp) {
            DLOG("[START] Failed to convert strings to UTF8");
            blockError = [NSError errorWithDomain:@"AirPlayServer" 
                                             code:2 
                                         userInfo:@{NSLocalizedDescriptionKey: @"Failed to convert strings to UTF8"}];
            self->_state = AirPlayServerStateError;
            [self _notifyStateChange];
            return;
        }
        
        strncpy(deviceNameBuf, deviceNameTmp, sizeof(deviceNameBuf) - 1);
        deviceNameBuf[sizeof(deviceNameBuf) - 1] = '\0';
        
        strncpy(hwAddrBuf, hwAddrTmp, sizeof(hwAddrBuf) - 1);
        hwAddrBuf[sizeof(hwAddrBuf) - 1] = '\0';
        
        int nameLen = (int)strlen(deviceNameBuf);
        int hwAddrLen = (int)strlen(hwAddrBuf);
        
        DLOG("[START] Device name: %s (%d), MAC: %s (%d)", deviceNameBuf, nameLen, hwAddrBuf, hwAddrLen);
        FLOG(@"[AirPlay] Device name: %s (%d), MAC: %s (%d)", deviceNameBuf, nameLen, hwAddrBuf, hwAddrLen);
        
        DLOG("[START] Preparing device ID for raop_init2");
        // Initialize RAOP with device ID (hwAddr format should be without colons for raop_init2)
        NSString *deviceId = [[macAddress stringByReplacingOccurrencesOfString:@":" withString:@""] lowercaseString];
        DLOG("[START] Device ID: %s", [deviceId UTF8String]);
        DLOG("[START] Calling raop_init2");
        int init_result = raop_init2(self->_raop, 1, [deviceId UTF8String], "");
        DLOG("[START] raop_init2 returned: %d", init_result);
        if (init_result < 0) {
            DLOG("[START] raop_init2 failed");
            FLOG(@"[AirPlay] raop_init2 failed with code: %d", init_result);
            blockError = [NSError errorWithDomain:@"AirPlayServer" 
                                             code:2 
                                         userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"raop_init2 failed: %d", init_result]}];
            self->_state = AirPlayServerStateError;
            [self _notifyStateChange];
            return;
        }
        
        DLOG("[START] Checking raop fields");
        // Access raop struct fields to verify initialization
        // We can't access internal struct directly, but we can check if httpd was set
        // by trying to call a function that requires it
        
        DLOG("[START] Calling raop_set_log_level");
        raop_set_log_level(self->_raop, LOGGER_INFO);
        raop_set_log_callback(self->_raop, raop_log_forward_cb, NULL);
        DLOG("[START] raop_set_log_level done");
        
        // Start HTTP server
        unsigned short port = 7000;
        DLOG("[START] Calling raop_set_port");
        raop_set_port(self->_raop, port);
        DLOG("[START] raop_set_port done");
        
        DLOG("[START] Calling raop_start_httpd");
        DLOG("[START] raop pointer: %p", self->_raop);
        if (!self->_raop) {
            DLOG("[START] ERROR: raop is NULL before raop_start_httpd");
            blockError = [NSError errorWithDomain:@"AirPlayServer" 
                                             code:3 
                                         userInfo:@{NSLocalizedDescriptionKey: @"RAOP is NULL before start_httpd"}];
            self->_state = AirPlayServerStateError;
            [self _notifyStateChange];
            return;
        }
        DLOG("[START] Checking httpd field via raop_is_running");
        int is_running = raop_is_running(self->_raop);
        DLOG("[START] raop_is_running returned: %d", is_running);
        
        int raop_result = raop_start_httpd(self->_raop, &port);
        DLOG("[START] raop_start_httpd returned: %d", raop_result);
        if (raop_result < 0) {
            blockError = [NSError errorWithDomain:@"AirPlayServer" 
                                             code:3 
                                         userInfo:@{NSLocalizedDescriptionKey: @"Failed to start RAOP HTTP server"}];
            raop_destroy(self->_raop);
            self->_raop = NULL;
            self->_state = AirPlayServerStateError;
            [self _notifyStateChange];
            return;
        }
        
        self->_port = port;
        FLOG(@"[AirPlay] RAOP server started on port %d", port);
        DLOG("[START] RAOP server started on port %d", port);
        
        // Initialize mDNS (hwAddr should be binary MAC address without colons)
        int dnssd_error = 0;
        
        // Convert MAC string "E1:4C:EC:3C:A9:30" to binary
        const char *macStr = [macAddress UTF8String];
        unsigned char hwAddrBin[6] = {0};
        sscanf(macStr, "%02hhx:%02hhx:%02hhx:%02hhx:%02hhx:%02hhx", 
               &hwAddrBin[0], &hwAddrBin[1], &hwAddrBin[2], 
               &hwAddrBin[3], &hwAddrBin[4], &hwAddrBin[5]);
        
        DLOG("[START] Calling dnssd_init with deviceName=%s hwAddrBin=[%02X:%02X:%02X:%02X:%02X:%02X]", 
             deviceNameBuf, hwAddrBin[0], hwAddrBin[1], hwAddrBin[2], 
             hwAddrBin[3], hwAddrBin[4], hwAddrBin[5]);
        
        // pin_pw: 1 = onscreen-PIN mode (pair-setup-pin SRP, see above);
        // 0 = open. Changing «Требовать PIN» restarts the server, so this
        // is re-read on every start.
        unsigned char pinPw = pinRequired ? 1 : 0;
        self->_dnssd = dnssd_init(deviceNameBuf, nameLen, (const char *)hwAddrBin, 6, pinPw, &dnssd_error);
        DLOG("[START] dnssd_init returned: %p, error: %d", self->_dnssd, dnssd_error);
        if (!self->_dnssd) {
            blockError = [NSError errorWithDomain:@"AirPlayServer" 
                                             code:4 
                                         userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"Failed to initialize mDNS: %d", dnssd_error]}];
            raop_stop_httpd(self->_raop);
            raop_destroy(self->_raop);
            self->_raop = NULL;
            self->_state = AirPlayServerStateError;
            [self _notifyStateChange];
            return;
        }
        
        raop_set_dnssd(self->_raop, self->_dnssd);
        DLOG("[START] raop_set_dnssd called");

        // Register RAOP service
        DLOG("[START] Calling dnssd_register_raop with port %d", port);
        int register_result = dnssd_register_raop(self->_dnssd, port);
        DLOG("[START] dnssd_register_raop returned: %d", register_result);
        if (register_result < 0) {
            blockError = [NSError errorWithDomain:@"AirPlayServer"
                                             code:5
                                         userInfo:@{NSLocalizedDescriptionKey: @"Failed to register RAOP service"}];
            dnssd_destroy(self->_dnssd);
            self->_dnssd = NULL;
            raop_stop_httpd(self->_raop);
            raop_destroy(self->_raop);
            self->_raop = NULL;
            self->_state = AirPlayServerStateError;
            [self _notifyStateChange];
            return;
        }

        // Register AirPlay service (for screen mirroring)
        DLOG("[START] Calling dnssd_register_airplay with port %d", port);
        int airplay_result = dnssd_register_airplay(self->_dnssd, port);
        DLOG("[START] dnssd_register_airplay returned: %d", airplay_result);
        if (airplay_result < 0) {
            FLOG(@"[AirPlay] Warning: Failed to register AirPlay service, but RAOP is running");
        }

        FLOG(@"[AirPlay] mDNS service registered: %@", self->_deviceName);
        DLOG("[START] mDNS service registered: %s", [self->_deviceName UTF8String]);
        
        self->_state = AirPlayServerStateRunning;
        [self _notifyStateChange];
        DLOG("[START] AirPlay server state changed to Running");
        success = YES;
    });
    
    if (error) *error = blockError;
    return success;
}

- (void)stop {
    dispatch_async(_queue, ^{
        if (self->_state == AirPlayServerStateStopped) {
            // The early return must still fire the completion:
            // AirPlayStateMachine blocks on it during restart/stop, and
            // skipping it wedges the caller's state queue forever.
            if (self->_stopCompletion) {
                self->_stopCompletion();
                self->_stopCompletion = nil;
            }
            return;
        }
        
        DLOG("[STOP] Stopping server...");
        videoGeneration++;
        
        if (self->_dnssd) {
            DLOG("[STOP] Unregistering mDNS services");
            dnssd_unregister_raop(self->_dnssd);
            dnssd_unregister_airplay(self->_dnssd);
            dnssd_destroy(self->_dnssd);
            self->_dnssd = NULL;
        }
        
        if (self->_raop) {
            DLOG("[STOP] Stopping RAOP server");
            DLOG("[STOP] Calling raop_stop_httpd");
            raop_stop_httpd(self->_raop);
            DLOG("[STOP] raop_stop_httpd done");
            DLOG("[STOP] Calling raop_destroy");
            raop_destroy(self->_raop);
            DLOG("[STOP] raop_destroy done");
            self->_raop = NULL;
        }
        
        if (self->_logger) {
            logger_destroy(self->_logger);
            self->_logger = NULL;
        }
        
        self->_state = AirPlayServerStateStopped;
        [self _notifyStateChange];
        DLOG("[STOP] Server stopped");
        
        // Notify that stop is complete
        if (self->_stopCompletion) {
            self->_stopCompletion();
            self->_stopCompletion = nil;
        }
    });
}

- (void)stopWithCompletion:(void (^)(void))completion {
    self->_stopCompletion = completion;
    [self stop];
}

- (void)_notifyStateChange {
    dispatch_async(dispatch_get_main_queue(), ^{
        [self.delegate airPlayServer:self didChangeState:self->_state];
    });
}

- (NSString *)_getMacAddress {
    // Pseudo-MAC from a stable per-device UUID for consistency.
    // identifierForVendor (iOS 6+) returns nil for apps installd never
    // registered - e.g. a manual /Applications install on a jailbroken
    // device - so fall back to a generated value persisted in defaults.
    NSString *uuid = [[[UIDevice currentDevice] identifierForVendor] UUIDString];
    NSString *sanitized = [uuid stringByReplacingOccurrencesOfString:@"-" withString:@""];
    if (sanitized.length < 12) {
        NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
        sanitized = [d stringForKey:@"ap_pseudoMacHex"];
        if (sanitized.length != 12) {
            CFUUIDRef cf = CFUUIDCreate(NULL);
            NSString *hex = [CFBridgingRelease(CFUUIDCreateString(NULL, cf))
                stringByReplacingOccurrencesOfString:@"-" withString:@""];
            CFRelease(cf);
            sanitized = [hex substringToIndex:12];
            [d setObject:sanitized forKey:@"ap_pseudoMacHex"];
            [d synchronize];
        }
    }

    NSMutableString *mac = [NSMutableString string];
    for (int i = 0; i < 12; i += 2) {
        if (i > 0) [mac appendString:@":"];
        [mac appendString:[sanitized substringWithRange:NSMakeRange(i, 2)]];
    }

    return mac;
}

@end
