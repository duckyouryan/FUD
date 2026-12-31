#import "AirPlayViewController.h"
#import "AirPlayStateMachine.h"
#import "FrameRenderer.h"
#import "VideoDecoder.h"
#import "AirPlayAudioPlayer.h"
#import "FileLogger.h"
#import "Auth/AuthManager.h"
#import "Discovery/ClientAnnouncer.h"
#import "Streaming/StreamingSession.h"
#import "Transport/TCPControlListener.h"
#import "Utils/Localization.h"
#import <AVFoundation/AVFoundation.h>

@interface AirPlayViewController () <AirPlayStateMachineDelegate, VideoDecoderDelegate, UIAlertViewDelegate,
                                     TCPControlListenerDelegate, StreamingSessionDelegate>
@property (nonatomic, strong) AirPlayStateMachine *stateMachine;
@property (nonatomic, strong) FrameRenderer *renderer;
@property (nonatomic, strong) VideoDecoder *decoder;
@property (nonatomic, strong) AirPlayAudioPlayer *audioPlayer;
@property (nonatomic, strong) NSString *currentDeviceName;
@property (nonatomic) AirPlayState previousState;
// FUD protocol side (server dials in, PROTOCOL.md v4)
@property (nonatomic, strong) StreamingSession *fudSession;
@property (nonatomic, strong) TCPControlListener *fudListener;
@property (nonatomic, strong) ClientAnnouncer *fudAnnouncer;
// Chrome: one screen that reads top to bottom - name, two status rows
// (AirPlay and FUD), the PIN card while someone is pairing, a hint row.
@property (nonatomic, strong) UILabel *nameLabel;
@property (nonatomic, strong) UILabel *nameCaptionLabel;
@property (nonatomic, strong) UILabel *airPlayStatusLabel;
@property (nonatomic, strong) UILabel *fudStatusLabel;
@property (nonatomic, strong) UILabel *pinCaptionLabel;
@property (nonatomic, strong) UILabel *pinLabel;
@property (nonatomic, strong) UILabel *hintLabel;
@property (nonatomic, strong) UILabel *renameHintLabel;
@property (nonatomic, strong) UILabel *pinToggleLabel;
@property (nonatomic, strong) UISwitch *pinSwitch;
// Bumped every time the PIN card is shown or hidden deliberately;
// invalidates the pending auto-hide from a previous showing.
@property (nonatomic) NSInteger pinGeneration;
// YES between didEnterBackground and didBecomeActive: iOS reclaims a
// suspended app's sockets, so the whole network stack (RAOP httpd, mdnsd
// announcements, FUD listener, FUD session) is torn down on the way out and
// rebuilt on return. Without this nothing recovered until an app restart.
@property (nonatomic) BOOL suspended;
@end

@implementation AirPlayViewController

- (void)viewDidLoad {
    [super viewDidLoad];

    self.view.backgroundColor = [UIColor blackColor];

    _currentDeviceName = [[UIDevice currentDevice] name];

    CGFloat centerX = self.view.bounds.size.width / 2;
    CGFloat centerY = self.view.bounds.size.height / 2;
    UIViewAutoresizing centerMask = UIViewAutoresizingFlexibleLeftMargin |
                                    UIViewAutoresizingFlexibleRightMargin |
                                    UIViewAutoresizingFlexibleTopMargin |
                                    UIViewAutoresizingFlexibleBottomMargin;
    UIViewAutoresizing bottomMask = UIViewAutoresizingFlexibleTopMargin |
                                    UIViewAutoresizingFlexibleLeftMargin |
                                    UIViewAutoresizingFlexibleRightMargin;
    CGFloat bottomY = self.view.bounds.size.height - 60;

    _nameCaptionLabel = [[UILabel alloc] initWithFrame:CGRectMake(centerX - 300, centerY - 200, 600, 20)];
    _nameCaptionLabel.textColor = [UIColor grayColor];
    _nameCaptionLabel.font = [UIFont systemFontOfSize:13];
    _nameCaptionLabel.textAlignment = NSTextAlignmentCenter;
    _nameCaptionLabel.backgroundColor = [UIColor clearColor];
    _nameCaptionLabel.autoresizingMask = centerMask;
    _nameCaptionLabel.text = L(@"name.caption");
    [self.view addSubview:_nameCaptionLabel];

    _nameLabel = [[UILabel alloc] initWithFrame:CGRectMake(centerX - 300, centerY - 170, 600, 50)];
    _nameLabel.textColor = [UIColor whiteColor];
    _nameLabel.font = [UIFont boldSystemFontOfSize:32];
    _nameLabel.textAlignment = NSTextAlignmentCenter;
    _nameLabel.backgroundColor = [UIColor clearColor];
    _nameLabel.autoresizingMask = centerMask;
    _nameLabel.text = _currentDeviceName;
    [self.view addSubview:_nameLabel];

    _airPlayStatusLabel = [[UILabel alloc] initWithFrame:CGRectMake(centerX - 300, centerY - 105, 600, 26)];
    _airPlayStatusLabel.textColor = [UIColor yellowColor];
    _airPlayStatusLabel.font = [UIFont systemFontOfSize:17];
    _airPlayStatusLabel.textAlignment = NSTextAlignmentCenter;
    _airPlayStatusLabel.backgroundColor = [UIColor clearColor];
    _airPlayStatusLabel.autoresizingMask = centerMask;
    _airPlayStatusLabel.text = L(@"status.airplay.starting");
    [self.view addSubview:_airPlayStatusLabel];

    _fudStatusLabel = [[UILabel alloc] initWithFrame:CGRectMake(centerX - 300, centerY - 75, 600, 26)];
    _fudStatusLabel.textColor = [UIColor lightGrayColor];
    _fudStatusLabel.font = [UIFont systemFontOfSize:17];
    _fudStatusLabel.textAlignment = NSTextAlignmentCenter;
    _fudStatusLabel.backgroundColor = [UIColor clearColor];
    _fudStatusLabel.autoresizingMask = centerMask;
    _fudStatusLabel.text = L(@"status.fud.waiting");
    [self.view addSubview:_fudStatusLabel];

    // The PIN card: one look for both protocols (FUD pairing and the AirPlay
    // password are the same code on this screen), up only while someone is
    // actually pairing.
    _pinCaptionLabel = [[UILabel alloc] initWithFrame:CGRectMake(centerX - 300, centerY - 20, 600, 22)];
    _pinCaptionLabel.textColor = [UIColor lightGrayColor];
    _pinCaptionLabel.font = [UIFont systemFontOfSize:15];
    _pinCaptionLabel.textAlignment = NSTextAlignmentCenter;
    _pinCaptionLabel.backgroundColor = [UIColor clearColor];
    _pinCaptionLabel.autoresizingMask = centerMask;
    _pinCaptionLabel.text = L(@"pin.caption");
    _pinCaptionLabel.hidden = YES;
    [self.view addSubview:_pinCaptionLabel];

    _pinLabel = [[UILabel alloc] initWithFrame:CGRectMake(centerX - 300, centerY + 2, 600, 70)];
    _pinLabel.textColor = [UIColor whiteColor];
    _pinLabel.font = [UIFont boldSystemFontOfSize:48];
    _pinLabel.textAlignment = NSTextAlignmentCenter;
    _pinLabel.backgroundColor = [UIColor clearColor];
    _pinLabel.autoresizingMask = centerMask;
    _pinLabel.hidden = YES;
    [self.view addSubview:_pinLabel];

    _hintLabel = [[UILabel alloc] initWithFrame:CGRectMake(centerX - 300, centerY + 95, 600, 50)];
    _hintLabel.textColor = [UIColor lightGrayColor];
    _hintLabel.font = [UIFont systemFontOfSize:14];
    _hintLabel.textAlignment = NSTextAlignmentCenter;
    _hintLabel.numberOfLines = 0;
    _hintLabel.backgroundColor = [UIColor clearColor];
    _hintLabel.autoresizingMask = centerMask;
    _hintLabel.text = L(@"hint.connect");
    [self.view addSubview:_hintLabel];

    _renameHintLabel = [[UILabel alloc] initWithFrame:CGRectMake(centerX - 300, bottomY - 34, 600, 20)];
    _renameHintLabel.textColor = [UIColor grayColor];
    _renameHintLabel.font = [UIFont systemFontOfSize:12];
    _renameHintLabel.textAlignment = NSTextAlignmentCenter;
    _renameHintLabel.backgroundColor = [UIColor clearColor];
    _renameHintLabel.autoresizingMask = bottomMask;
    _renameHintLabel.text = L(@"hint.rename");
    [self.view addSubview:_renameHintLabel];

    // «Require PIN»: one switch gates FUD pairing and the AirPlay password.
    _pinToggleLabel = [[UILabel alloc] initWithFrame:CGRectMake(centerX - 140, bottomY, 130, 31)];
    _pinToggleLabel.text = L(@"toggle.require_pin");
    _pinToggleLabel.textColor = [UIColor lightGrayColor];
    _pinToggleLabel.font = [UIFont systemFontOfSize:14];
    _pinToggleLabel.textAlignment = NSTextAlignmentRight;
    _pinToggleLabel.backgroundColor = [UIColor clearColor];
    _pinToggleLabel.autoresizingMask = bottomMask;
    [self.view addSubview:_pinToggleLabel];

    _pinSwitch = [[UISwitch alloc] initWithFrame:CGRectMake(centerX + 10, bottomY, 51, 31)];
    _pinSwitch.autoresizingMask = bottomMask;
    [_pinSwitch addTarget:self
                   action:@selector(_pinSwitchChanged:)
         forControlEvents:UIControlEventValueChanged];
    [self.view addSubview:_pinSwitch];
    _pinSwitch.on = [[AuthManager shared] requirePIN];

    // Rename: double-tap the device name, alert prefills the current one.
    _nameLabel.userInteractionEnabled = YES;
    UITapGestureRecognizer *doubleTap =
        [[UITapGestureRecognizer alloc] initWithTarget:self
                                                action:@selector(_renameTapped:)];
    doubleTap.numberOfTapsRequired = 2;
    [_nameLabel addGestureRecognizer:doubleTap];

    // Setup renderer
    _renderer = [[FrameRenderer alloc] init];
    _renderer.displayView.frame = self.view.bounds;
    _renderer.displayView.autoresizingMask = UIViewAutoresizingFlexibleWidth |
        UIViewAutoresizingFlexibleHeight;
    _renderer.displayView.hidden = YES;
    [self.view addSubview:_renderer.displayView];

    // Setup decoder
    _decoder = [VideoDecoder decoderForCodec:VideoCodecTypeAVC];
    _decoder.delegate = self;
    _decoder.dropsOnOverload = NO;

    // Setup audio player
    _audioPlayer = [[AirPlayAudioPlayer alloc] init];

    // Setup state machine
    _stateMachine = [[AirPlayStateMachine alloc] initWithDeviceName:_currentDeviceName];
    _stateMachine.delegate = self;

    // Start AirPlay receiver
    [_stateMachine start];

    // Start the FUD side: listen for control connections, announce ourselves
    [self _startFUD];

    // Screen lock / app hide = background on iOS, and a suspended app's
    // sockets do not survive it. Tear down and rebuild deliberately instead
    // of letting them die silently (dead httpd, spinning mdnsd, refused FUD
    // dials - all observed).
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    [nc addObserver:self selector:@selector(_appDidEnterBackground)
               name:UIApplicationDidEnterBackgroundNotification object:nil];
    [nc addObserver:self selector:@selector(_appDidBecomeActive)
               name:UIApplicationDidBecomeActiveNotification object:nil];
}

#pragma mark - App lifecycle (socket stack teardown/rebuild)

- (void)_appDidEnterBackground {
    _suspended = YES;
    FLOG(@"[AirPlayVC] Backgrounded - tearing down network stack");
    [UIApplication sharedApplication].idleTimerDisabled = NO;
    [self _hidePIN];
    _fudStatusLabel.text = L(@"status.fud.waiting");
    _fudStatusLabel.textColor = [UIColor lightGrayColor];

    // A few seconds of runloop for the teardown: stop blocks on the C-core
    // shutdown, which outlives the default background grace without this.
    UIBackgroundTaskIdentifier bg = UIBackgroundTaskInvalid;
    if ([[UIApplication sharedApplication] respondsToSelector:@selector(beginBackgroundTaskWithName:expirationHandler:)]) {
        bg = [[UIApplication sharedApplication] beginBackgroundTaskWithName:@"fud.suspend" expirationHandler:nil];
    }

    // Clean disconnect beats a zombie link: the server hears the drop at
    // once (display grace) instead of discovering it by heartbeat timeout.
    // -disconnect is user-initiated semantics and deliberately does NOT
    // notify the delegate - but the UI restore (chrome back, renderer view
    // gone, session released) lives in sessionDidDisconnect, so drive it
    // explicitly. Its stateMachine start is suppressed by _suspended.
    StreamingSession *session = _fudSession;
    [session disconnect];
    if (session)
        [self sessionDidDisconnect:session];
    [_stateMachine stop];
    [_fudListener stop];
    [_fudAnnouncer stop];
    FLOGFlush("suspended");

    if (bg != UIBackgroundTaskInvalid) {
        [[UIApplication sharedApplication] endBackgroundTask:bg];
    }
}

- (void)_appDidBecomeActive {
    if (!_suspended) return;
    _suspended = NO;
    FLOG(@"[AirPlayVC] Foregrounded - rebuilding network stack");
    [_renderer noteResumeFromSuspend];
    // The decoder too: a VT session whose create/decode spanned the freeze
    // is cursed (DecodeFrame blocks on it forever, observed), and a plain
    // -reset can never run because its queue is already wedged behind that
    // call. Only a fresh instance is safe; the old one is left for VT to
    // leak quietly.
    _decoder.delegate = nil;
    _decoder = [VideoDecoder decoderForCodec:VideoCodecTypeAVC];
    _decoder.delegate = self;
    _decoder.dropsOnOverload = NO;
    // The audio queue and session do not reliably survive suspension either.
    float volume = _audioPlayer.volume;
    [_audioPlayer stop];
    _audioPlayer = [[AirPlayAudioPlayer alloc] init];
    _audioPlayer.volume = volume;
    [_fudListener startOnPort:7878];
    [_stateMachine start];
    [self _startFUDAnnouncer];
}

- (void)_startFUD {
    _fudListener = [[TCPControlListener alloc] init];
    _fudListener.delegate = self;
    [_fudListener startOnPort:7878];

    [self _startFUDAnnouncer];
}

- (void)_startFUDAnnouncer {
    AuthManager *auth = [AuthManager shared];
    if (!_fudAnnouncer)
        _fudAnnouncer = [[ClientAnnouncer alloc] init];
    [_fudAnnouncer startWithName:_currentDeviceName
                            uuid:auth.deviceUUID
                            port:7878
                      deviceInfo:[StreamingSession deviceObjectWithSafeArea:UIEdgeInsetsZero
                                                                      known:NO]];
}

// All the labels and the switch: hidden while either protocol is streaming,
// visible otherwise.
- (void)_setChromeHidden:(BOOL)hidden {
    _nameLabel.hidden = hidden;
    _nameCaptionLabel.hidden = hidden;
    _airPlayStatusLabel.hidden = hidden;
    _fudStatusLabel.hidden = hidden;
    _hintLabel.hidden = hidden;
    _renameHintLabel.hidden = hidden;
    _pinToggleLabel.hidden = hidden;
    _pinSwitch.hidden = hidden;
    if (hidden)
        [self _hidePIN];
}

- (void)_showPIN:(NSString *)pin {
    _pinLabel.text = pin;
    _pinCaptionLabel.hidden = NO;
    _pinLabel.hidden = NO;
    // macOS closes the pairing connection right after pair-pin-start, long
    // before the user has typed anything into its password dialog - so the
    // PIN cannot be tied to connection/state lifetimes. It goes down when
    // the stream starts (or pairing completes), or on its own after the
    // dialog has surely died.
    _pinGeneration++;
    NSInteger gen = _pinGeneration;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(90 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (self->_pinGeneration == gen) {
            self->_pinCaptionLabel.hidden = YES;
            self->_pinLabel.hidden = YES;
        }
    });
}

- (void)_hidePIN {
    _pinGeneration++;
    _pinCaptionLabel.hidden = YES;
    _pinLabel.hidden = YES;
}

- (void)_pinSwitchChanged:(UISwitch *)sw {
    FLOG(@"[AirPlayVC] requirePIN -> %d", sw.on);
    [AuthManager shared].requirePIN = sw.on;
    // The password requirement lives in the mDNS advertisement and the RAOP
    // handshake, both read at server start: re-advertise by restarting.
    [_stateMachine restartWithName:_currentDeviceName];
}

- (void)_renameTapped:(UIGestureRecognizer *)gesture {
    if (gesture.state != UIGestureRecognizerStateBegan &&
        gesture.state != UIGestureRecognizerStateRecognized)
        return;
    UIAlertView *alert = [[UIAlertView alloc]
            initWithTitle:L(@"rename.title")
                  message:nil
                 delegate:self
        cancelButtonTitle:L(@"common.cancel")
        otherButtonTitles:L(@"common.ok"), nil];
    alert.alertViewStyle = UIAlertViewStylePlainTextInput;
    [[alert textFieldAtIndex:0] setText:_currentDeviceName];
    [alert show];
}

- (void)alertView:(UIAlertView *)alertView
    clickedButtonAtIndex:(NSInteger)buttonIndex {
    if (buttonIndex == alertView.cancelButtonIndex)
        return;
    NSString *newName = [alertView textFieldAtIndex:0].text;
    if (newName.length == 0)
        return;

    FLOG(@"[AirPlayVC] Applying new device name: %@", newName);
    _currentDeviceName = newName;
    _nameLabel.text = newName;

    // Restart server with new name
    [_stateMachine restartWithName:newName];
}

- (UIInterfaceOrientationMask)supportedInterfaceOrientations {
    return UIInterfaceOrientationMaskLandscape;
}

- (void)dealloc {
    FLOG(@"[AirPlayVC] Deallocating");
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    [_stateMachine stop];
    [_decoder reset];
    [_audioPlayer stop];
    [_renderer reset];
}

#pragma mark - AirPlayStateMachineDelegate

- (void)stateMachineDidChangeState:(AirPlayState)state {
    FLOG(@"[AirPlayVC] State changed: %ld", (long)state);
    // Capture before overwriting: the checks below need the state we are
    // LEAVING. Reading _previousState after `_previousState = state` always
    // compares the state to itself - the FUD announcer restart used to be
    // dead code because of exactly that.
    AirPlayState prev = _previousState;

    // Leaving a client session back to idle-running: tear down the media
    // pipeline so the next connection starts from a clean decoder, audio
    // queue, and renderer.
    if (state == AirPlayStateRunning &&
        (prev == AirPlayStateConnected ||
         prev == AirPlayStateStreaming ||
         prev == AirPlayStateDisconnecting)) {
        FLOG(@"[AirPlayVC] Session ended, resetting pipeline");
        [_decoder reset];
        [_audioPlayer flush];
        [_renderer reset];
    }
    _previousState = state;

    switch (state) {
        case AirPlayStateIdle:
            _airPlayStatusLabel.text = L(@"status.airplay.stopped");
            _airPlayStatusLabel.textColor = [UIColor grayColor];
            break;

        case AirPlayStateStarting:
            _airPlayStatusLabel.text = L(@"status.airplay.starting");
            _airPlayStatusLabel.textColor = [UIColor yellowColor];
            break;

        case AirPlayStateRunning:
            _airPlayStatusLabel.text = L(@"status.airplay.ready");
            _airPlayStatusLabel.textColor = [UIColor greenColor];
            break;

        case AirPlayStateConnected:
            _airPlayStatusLabel.text = L(@"status.airplay.connecting");
            _airPlayStatusLabel.textColor = [UIColor yellowColor];
            break;

        case AirPlayStateStreaming:
            _airPlayStatusLabel.text = L(@"status.airplay.streaming");
            // A receiver is a display: keep the screen on while someone is
            // mirroring to it. Manual lock still works - this only gates the
            // idle timer. Reset in _appDidEnterBackground and on stream end.
            [UIApplication sharedApplication].idleTimerDisabled = YES;
            // One protocol at a time: while AirPlay is streaming, the FUD
            // side is not discoverable (see the restart below).
            [_fudAnnouncer stop];
            [self _setChromeHidden:YES];
            _renderer.displayView.hidden = NO;
            break;

        case AirPlayStateDisconnecting:
            _airPlayStatusLabel.text = L(@"status.airplay.disconnecting");
            _airPlayStatusLabel.textColor = [UIColor orangeColor];
            break;

        case AirPlayStateError:
            _airPlayStatusLabel.text = L(@"status.airplay.error");
            _airPlayStatusLabel.textColor = [UIColor redColor];
            break;
    }

    // Show UI when not streaming
    if (state != AirPlayStateStreaming) {
        // Exiting a stream: the FUD side becomes discoverable again.
        if (prev == AirPlayStateStreaming)
            [self _startFUDAnnouncer];
        if (prev == AirPlayStateStreaming)
            [UIApplication sharedApplication].idleTimerDisabled = NO;
        [self _setChromeHidden:NO];
        _renderer.displayView.hidden = YES;
    }
}

#pragma mark - FUD (server dials in, protocol v4)

- (void)listener:(TCPControlListener *)listener
    didAcceptTransport:(TCPControlTransport *)transport
                fromIP:(NSString *)ip {
    // Busy: AirPlay streaming/connected preempts FUD dial-ins (one protocol
    // at a time - the announcer is stopped, the door is closed).
    // A second FUD accept while FUD streams is NOT busy: that's the
    // sibling path (USB + Wi-Fi) joining the live session. Strangers are
    // told apart at hello time (token check in the session): without the
    // token they never get CONFIG and can't steer UDP.
    BOOL airBusy = _previousState == AirPlayStateStreaming ||
                   _previousState == AirPlayStateConnected;
    if (airBusy) {
        FLOG(@"[FUD] Rejecting connection from %@ - airplay busy", ip);
        [transport disconnect];
        return;
    }

    FLOG(@"[FUD] Server dialled in from %@", ip);
    // Multi-path: the server opens ONE TCP per path (USB + Wi-Fi) to the
    // same device. A second FUD accept is the sibling path joining - attach
    // it to the live session so its CONFIG joins the collection and UDP can
    // ride the cable. Only a session that is already gone gets replaced.
    // (AirPlay vs FUD preemption below is a different axis and stays.)
    if (_fudSession) {
        [_fudSession attachAcceptedTransport:transport serverIP:ip];
        FLOGSetServer(ip);
        return;
    }
    _fudSession = [[StreamingSession alloc] init];
    _fudSession.delegate = self;
    _fudSession.renderer.displayView.frame = self.view.bounds;
    _fudSession.renderer.displayView.hidden = YES;
    [self.view addSubview:_fudSession.renderer.displayView];
    [_fudSession attachAcceptedTransport:transport serverIP:ip];

    // Logs forward to the collector on the Mac we're streaming from
    FLOGSetServer(ip);

    _fudStatusLabel.text = L(@"status.fud.connected");
    _fudStatusLabel.textColor = [UIColor greenColor];
}

- (void)sessionDidConnect:(StreamingSession *)session {}
- (void)session:(StreamingSession *)session didChangeConnectionState:(SessionConnectionState)state {}
- (void)session:(StreamingSession *)session didUpdateStats:(StreamingStats *)stats {}
- (void)session:(StreamingSession *)session didEncounterError:(NSError *)error {}

- (void)session:(StreamingSession *)session shouldDisplayPIN:(NSString *)pin {
    [self _showPIN:pin];
    _fudStatusLabel.text = L(@"status.fud.pin");
    _fudStatusLabel.textColor = [UIColor yellowColor];
}

- (void)session:(StreamingSession *)session didAuthenticate:(BOOL)success {
    if (success) {
        [self _hidePIN];
        _fudStatusLabel.text = L(@"status.fud.connected");
        _fudStatusLabel.textColor = [UIColor greenColor];
    }
}

- (void)session:(StreamingSession *)session
    didStartStreamingWithSize:(CGSize)size {
    FLOG(@"[FUD] Streaming started: %.0fx%.0f", size.width, size.height);
    [UIApplication sharedApplication].idleTimerDisabled = YES;
    // One protocol at a time: while FUD streams, AirPlay is not discoverable
    // (restarted in sessionDidDisconnect).
    [_stateMachine stop];
    [self _setChromeHidden:YES];
    session.renderer.displayView.hidden = NO;
}

- (void)sessionDidDisconnect:(StreamingSession *)session {
    if (session != _fudSession)
        return;
    [session.renderer.displayView removeFromSuperview];
    _fudSession = nil;
    [self _hidePIN];
    [UIApplication sharedApplication].idleTimerDisabled = NO;
    _fudStatusLabel.text = L(@"status.fud.waiting");
    _fudStatusLabel.textColor = [UIColor lightGrayColor];
    // The AirPlay receiver goes back on the air. While suspended everything
    // stays down on purpose - _appDidBecomeActive owns the rebuild.
    if (!_suspended)
        [_stateMachine start];
    if (_previousState != AirPlayStateStreaming)
        [self _setChromeHidden:NO];
}

- (void)stateMachine:(AirPlayStateMachine *)stateMachine shouldDisplayPIN:(NSString *)pin {
    FLOG(@"[AirPlayVC] show AirPlay PIN %@", pin);
    [self _showPIN:pin];
}

- (void)stateMachineDidEncounterError:(NSError *)error {
    FLOG(@"[AirPlayVC] Error: %@", error);
    _airPlayStatusLabel.text = error.localizedDescription;
    _airPlayStatusLabel.textColor = [UIColor redColor];
}

- (void)stateMachine:(AirPlayStateMachine *)stateMachine didReceiveVideoData:(NSData *)data {
    [_decoder decodeFrameData:data firstPacketTime:CFAbsoluteTimeGetCurrent()];
}

- (void)stateMachine:(AirPlayStateMachine *)stateMachine didReceiveAudioData:(NSData *)data compressionType:(uint8_t)ct rtpTime:(uint32_t)rtpTime {
    [_audioPlayer enqueueAACData:data rtpTime:rtpTime];
}

- (void)stateMachine:(AirPlayStateMachine *)stateMachine didSetVolume:(float)volume {
    _audioPlayer.volume = volume;
}

- (void)stateMachineAudioDidFlush:(AirPlayStateMachine *)stateMachine {
    [_audioPlayer flush];
}

#pragma mark - VideoDecoderDelegate

- (void)decoder:(VideoDecoder *)decoder didDecodePixelBuffer:(CVPixelBufferRef)pixelBuffer timing:(VideoFrameTiming)timing {
    [_renderer displayPixelBuffer:pixelBuffer];
}

- (void)decoder:(VideoDecoder *)decoder didChangeResolution:(CGSize)resolution {
    FLOG(@"[AirPlayVC] Resolution changed: %.0fx%.0f", resolution.width, resolution.height);
}

- (void)decoderDidReceiveKeyframe:(VideoDecoder *)decoder {
    FLOG(@"[AirPlayVC] Received keyframe");
}

// AirPlay is TCP: there is no packet loss to recover from, and no way to ask
// the Mac for an IDR out of band. Overload drop mode just waits for the next
// periodic keyframe.
- (void)decoderNeedsKeyframe:(VideoDecoder *)decoder {
    FLOG(@"[AirPlayVC] Decoder overloaded - waiting for next keyframe");
}

@end
