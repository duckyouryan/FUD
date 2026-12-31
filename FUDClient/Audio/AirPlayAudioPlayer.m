#import "AirPlayAudioPlayer.h"
#import <AudioToolbox/AudioToolbox.h>
#import <AVFoundation/AVFoundation.h>
#import "aacdecoder_lib.h"
#import "FileLogger.h"

static const uint32_t kAudioSampleRate = 44100;
static const int kNumQueueBuffers = 10;
static const UInt32 kQueueBufferSize = 4096;
static const int kPrimeBufferCount = 5;
static const int kRtpHistorySize = 8;

@interface AirPlayAudioPlayer () {
    HANDLE_AACDECODER _decoder;
    AudioQueueRef _audioQueue;
    AudioQueueBufferRef _buffers[kNumQueueBuffers];
    BOOL _bufferBusy[kNumQueueBuffers];
    dispatch_queue_t _queue;
    uint32_t _rtpHistory[kRtpHistorySize];
    int _rtpHistoryCount;
    int _busyCount;
    int _underruns;
    CFAbsoluteTime _startedAt;
    BOOL _playing;
    BOOL _decoderReady;
    CFAbsoluteTime _fullSince;
}
@end

@implementation AirPlayAudioPlayer

static void AudioOutputCallback(void *inUserData, AudioQueueRef inAQ, AudioQueueBufferRef inBuffer) {
    AirPlayAudioPlayer *self = (__bridge AirPlayAudioPlayer *)inUserData;
    dispatch_async(self->_queue, ^{
        for (int i = 0; i < kNumQueueBuffers; i++) {
            if (self->_buffers[i] == inBuffer && self->_bufferBusy[i]) {
                self->_bufferBusy[i] = NO;
                self->_busyCount--;
                break;
            }
        }
        // Ran dry: hold playback until the cushion is rebuilt, otherwise
        // every late packet is an audible gap.
        if (self->_busyCount == 0 && self->_playing) {
            AudioQueuePause(self->_audioQueue);
            self->_playing = NO;
            FLOG(@"[Audio] underrun #%d", ++self->_underruns);
        }
    });
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _queue = dispatch_queue_create("com.airplay.audio", DISPATCH_QUEUE_SERIAL);
        _volume = 1.0f;

        // Off the caller's thread: a hung mediaserverd blocks these calls, and
        // on the main thread that got the app killed at launch.
        dispatch_async(_queue, ^{
            [self _setup];
        });
    }
    return self;
}

- (void)_setup {
        // Playback category: ignore the mute switch, route to speaker.
        AVAudioSession *session = [AVAudioSession sharedInstance];
        NSError *sessionError = nil;
        [session setCategory:AVAudioSessionCategoryPlayback error:&sessionError];
        if (sessionError) {
            FLOG(@"[Audio] AVAudioSession category failed: %@", sessionError);
        }
        [session setActive:YES error:&sessionError];

        _decoder = aacDecoder_Open(TT_MP4_RAW, 1);
        if (!_decoder) {
            FLOG(@"[Audio] aacDecoder_Open failed");
        } else {
            // AudioSpecificConfig for AAC-ELD 44.1kHz stereo (UxPlay codec_data "f8e85000")
            UCHAR asc[] = { 0xf8, 0xe8, 0x50, 0x00 };
            UCHAR *ascPtr = asc;
            UINT ascLen = sizeof(asc);
            AAC_DECODER_ERROR err = aacDecoder_ConfigRaw(_decoder, &ascPtr, &ascLen);
            FLOG(@"[Audio] fdk ConfigRaw: %d", (int)err);
            _decoderReady = (err == AAC_DEC_OK);
        }

        AudioStreamBasicDescription asbd = {0};
        asbd.mSampleRate = kAudioSampleRate;
        asbd.mFormatID = kAudioFormatLinearPCM;
        asbd.mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked;
        asbd.mBitsPerChannel = 16;
        asbd.mChannelsPerFrame = 2;
        asbd.mFramesPerPacket = 1;
        asbd.mBytesPerFrame = 4;
        asbd.mBytesPerPacket = 4;

        OSStatus status = AudioQueueNewOutput(&asbd, AudioOutputCallback, (__bridge void *)self,
                                              NULL, NULL, 0, &_audioQueue);
        if (status != noErr) {
            FLOG(@"[Audio] AudioQueueNewOutput (PCM) failed: %d", (int)status);
            _audioQueue = NULL;
            return;
        }

        for (int i = 0; i < kNumQueueBuffers; i++) {
            status = AudioQueueAllocateBuffer(_audioQueue, kQueueBufferSize, &_buffers[i]);
            if (status != noErr) {
                FLOG(@"[Audio] AudioQueueAllocateBuffer %d failed: %d", i, (int)status);
                break;
            }
        }

    if (_audioQueue) {
        AudioQueueSetParameter(_audioQueue, kAudioQueueParam_Volume, _volume);
    }
}

- (void)dealloc {
    [self stop];
    if (_decoder) {
        aacDecoder_Close(_decoder);
    }
    if (_audioQueue) {
        AudioQueueDispose(_audioQueue, true);
    }
}

- (void)setVolume:(float)volume {
    _volume = volume;
    dispatch_async(_queue, ^{
        if (self->_audioQueue) {
            AudioQueueSetParameter(self->_audioQueue, kAudioQueueParam_Volume, volume);
        }
    });
}

- (BOOL)_isDuplicateRtp:(uint32_t)rtpTime {
    for (int i = 0; i < _rtpHistoryCount; i++) {
        if (_rtpHistory[i] == rtpTime) {
            return YES;
        }
    }
    if (_rtpHistoryCount < kRtpHistorySize) {
        _rtpHistory[_rtpHistoryCount++] = rtpTime;
    } else {
        memmove(_rtpHistory, _rtpHistory + 1, sizeof(_rtpHistory) - sizeof(uint32_t));
        _rtpHistory[kRtpHistorySize - 1] = rtpTime;
    }
    return NO;
}

- (void)_enqueuePCM:(NSData *)pcm {
    int freeIndex = -1;
    for (int i = 0; i < kNumQueueBuffers; i++) {
        if (_buffers[i] && !_bufferBusy[i]) {
            freeIndex = i;
            break;
        }
    }
    if (freeIndex < 0) {
        // A burst while the queue is still starting fills all buffers too:
        // drop the packet, reset only if nothing drained for a whole second.
        CFAbsoluteTime time = CFAbsoluteTimeGetCurrent();
        if (_fullSince == 0) {
            _fullSince = time;
        }
        if (time - _fullSince < 1.0) {
            return;
        }
        _fullSince = 0;
        // Wedge: 16 enqueued buffers that the queue never completes (e.g. it
        // was started while the audio session was not up, or it stalled
        // mid-resume). Nothing enqueues past this point ever again, which is
        // the permanent silence. The only way out is a hard reset of the
        // queue contents.
        static int wedgeCount = 0;
        wedgeCount++;
        if (wedgeCount % 50 == 1) {
            FLOG(@"[Audio] queue wedged (busy map full) - hard reset #%d", wedgeCount);
        }
        AudioQueueStop(_audioQueue, true);
        memset(_bufferBusy, 0, sizeof(_bufferBusy));
        _busyCount = 0;
        _playing = NO;
        return;
    }

    _fullSince = 0;
    AudioQueueBufferRef buffer = _buffers[freeIndex];
    memcpy(buffer->mAudioData, pcm.bytes, pcm.length);
    buffer->mAudioDataByteSize = (UInt32)pcm.length;

    OSStatus status = AudioQueueEnqueueBuffer(_audioQueue, buffer, 0, NULL);
    if (status != noErr) {
        static int errorCount = 0;
        if (++errorCount % 100 == 1) {
            FLOG(@"[Audio] PCM enqueue failed: %d (count=%d)", (int)status, errorCount);
        }
        return;
    }
    _bufferBusy[freeIndex] = YES;
    _busyCount++;

    static int pcmCount = 0;
    if (++pcmCount % 400 == 1) {
        FLOG(@"[Audio] enqueue #%d buffered=%d", pcmCount, _busyCount);
    }

    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (!_playing) {
        if (_busyCount >= kPrimeBufferCount) {
            status = AudioQueueStart(_audioQueue, NULL);
            _playing = (status == noErr);
            _startedAt = now;
            if (status != noErr) {
                FLOG(@"[Audio] AudioQueueStart: %d", (int)status);
            }
        }
        return;
    }

    // The system can stop the queue behind our back (interruption, route).
    UInt32 running = 0, propSize = sizeof(running);
    AudioQueueGetProperty(_audioQueue, kAudioQueueProperty_IsRunning,
                          &running, &propSize);
    if (!running && now - _startedAt > 0.5) {
        _startedAt = now;
        status = AudioQueueStart(_audioQueue, NULL);
        FLOG(@"[Audio] AudioQueueStart (restart): %d", (int)status);
    }
}

- (void)enqueueAACData:(NSData *)data rtpTime:(uint32_t)rtpTime {
    if (data.length == 0) {
        return;
    }
    dispatch_async(_queue, ^{
        if (!self->_decoderReady || !self->_audioQueue) {
            return;
        }
        if ([self _isDuplicateRtp:rtpTime]) {
            return;
        }

        UCHAR *inBuffer = (UCHAR *)data.bytes;
        UINT inBufferSize = (UINT)data.length;
        UINT bytesValid = inBufferSize;
        AAC_DECODER_ERROR err = aacDecoder_Fill(self->_decoder, &inBuffer, &inBufferSize, &bytesValid);
        if (err != AAC_DEC_OK) {
            static int fillErrors = 0;
            if (++fillErrors % 100 == 1) {
                FLOG(@"[Audio] fdk Fill error: %d (count=%d)", (int)err, fillErrors);
            }
            return;
        }

        INT_PCM pcmBuffer[2048];
        err = aacDecoder_DecodeFrame(self->_decoder, pcmBuffer, 2048, 0);
        if (err != AAC_DEC_OK && err != AAC_DEC_NOT_ENOUGH_BITS) {
            static int decodeErrors = 0;
            if (++decodeErrors % 100 == 1) {
                FLOG(@"[Audio] fdk DecodeFrame error: %d (count=%d)", (int)err, decodeErrors);
            }
            return;
        }

        CStreamInfo *info = aacDecoder_GetStreamInfo(self->_decoder);
        if (!info || info->frameSize <= 0) {
            return;
        }
        static BOOL formatLogged = NO;
        if (!formatLogged) {
            formatLogged = YES;
            FLOG(@"[Audio] fdk stream: %d Hz, %d ch, frameSize=%d",
                  (int)info->sampleRate, (int)info->numChannels, (int)info->frameSize);
        }

        NSUInteger pcmBytes = (NSUInteger)info->frameSize * info->numChannels * sizeof(INT_PCM);
        if (pcmBytes == 0 || pcmBytes > kQueueBufferSize) {
            return;
        }
        [self _enqueuePCM:[NSData dataWithBytes:pcmBuffer length:pcmBytes]];
    });
}

- (void)flush {
    dispatch_async(_queue, ^{
        if (self->_audioQueue) {
            AudioQueueStop(self->_audioQueue, true);
        }
        self->_playing = NO;
        self->_busyCount = 0;
        self->_rtpHistoryCount = 0;
        memset(self->_bufferBusy, 0, sizeof(self->_bufferBusy));
        if (self->_decoder) {
            aacDecoder_Close(self->_decoder);
            self->_decoder = aacDecoder_Open(TT_MP4_RAW, 1);
            UCHAR asc[] = { 0xf8, 0xe8, 0x50, 0x00 };
            UCHAR *ascPtr = asc;
            UINT ascLen = sizeof(asc);
            aacDecoder_ConfigRaw(self->_decoder, &ascPtr, &ascLen);
        }
    });
}

- (void)stop {
    dispatch_sync(_queue, ^{
        if (self->_audioQueue && self->_playing) {
            AudioQueueStop(self->_audioQueue, true);
        }
        self->_playing = NO;
    });
}

@end
