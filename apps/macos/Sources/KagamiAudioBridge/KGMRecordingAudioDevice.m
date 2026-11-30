#import "KagamiAudioBridge.h"
#import "KGMRTCAudioDevice.h"

#import <mach/mach_time.h>

enum { kRecFramesPer10ms = 480, kRecChannels = 2 };

@interface KGMRecordingAudioDevice () <RTCAudioDevice> {
  NSLock *_lock;
  NSMutableData *_recorded;
  id<RTCAudioDeviceDelegate> _delegate;
  dispatch_queue_t _queue;
  dispatch_source_t _timer;
  Float64 _sampleTime;
  BOOL _initialized;
  BOOL _playoutInitialized;
  BOOL _playing;
  BOOL _recordingInitialized;
  BOOL _recording;
}
@end

@implementation KGMRecordingAudioDevice

- (instancetype)init {
  if ((self = [super init])) {
    _lock = [NSLock new];
    _recorded = [NSMutableData new];
    _queue = dispatch_queue_create("es.kagami.mac.audio-recorder", DISPATCH_QUEUE_SERIAL);
  }
  return self;
}

- (NSData *)recordedSamples {
  [_lock lock];
  NSData *copy = [_recorded copy];
  [_lock unlock];
  return copy;
}

- (void)pullChunk {
  id<RTCAudioDeviceDelegate> delegate = _delegate;
  if (!delegate || !_playing) return;
  int16_t chunk[kRecFramesPer10ms * kRecChannels];
  AudioBufferList list;
  list.mNumberBuffers = 1;
  list.mBuffers[0].mNumberChannels = (UInt32)kRecChannels;
  list.mBuffers[0].mDataByteSize = (UInt32)sizeof(chunk);
  list.mBuffers[0].mData = chunk;
  AudioUnitRenderActionFlags flags = 0;
  AudioTimeStamp stamp;
  memset(&stamp, 0, sizeof(stamp));
  stamp.mSampleTime = _sampleTime;
  stamp.mHostTime = mach_absolute_time();
  stamp.mFlags = kAudioTimeStampSampleTimeValid | kAudioTimeStampHostTimeValid;
  _sampleTime += kRecFramesPer10ms;
  if (delegate.getPlayoutData(&flags, &stamp, 0, (UInt32)kRecFramesPer10ms, &list) != noErr) return;
  [_lock lock];
  [_recorded appendBytes:chunk length:sizeof(chunk)];
  [_lock unlock];
}

- (double)deviceInputSampleRate { return 48000.0; }
- (NSTimeInterval)inputIOBufferDuration { return 0.01; }
- (NSInteger)inputNumberOfChannels { return 2; }
- (NSTimeInterval)inputLatency { return 0.0; }
- (double)deviceOutputSampleRate { return 48000.0; }
- (NSTimeInterval)outputIOBufferDuration { return 0.01; }
- (NSInteger)outputNumberOfChannels { return 2; }
- (NSTimeInterval)outputLatency { return 0.0; }
- (BOOL)isInitialized { return _initialized; }

- (BOOL)initializeWithDelegate:(id<RTCAudioDeviceDelegate>)delegate {
  _delegate = delegate;
  _initialized = YES;
  return YES;
}

- (BOOL)terminateDevice {
  [self stopPlayout];
  _delegate = nil;
  _initialized = NO;
  return YES;
}

- (BOOL)isPlayoutInitialized { return _playoutInitialized; }
- (BOOL)initializePlayout { _playoutInitialized = YES; return YES; }
- (BOOL)isPlaying { return _playing; }

- (BOOL)startPlayout {
  if (_playing) return YES;
  _playing = YES;
  // Hilo propio con plazos absolutos: el ADM espera que se tire del playout a
  // cadencia regular, como haria un hilo de audio de hardware.
  __weak KGMRecordingAudioDevice *weakSelf = self;
  NSThread *thread = [[NSThread alloc] initWithBlock:^{
    mach_timebase_info_data_t tb;
    mach_timebase_info(&tb);
    uint64_t period = (10 * NSEC_PER_MSEC) * tb.denom / tb.numer;
    uint64_t next = mach_absolute_time();
    while (YES) {
      KGMRecordingAudioDevice *strongSelf = weakSelf;
      if (!strongSelf || !strongSelf->_playing) break;
      [strongSelf pullChunk];
      strongSelf = nil;
      next += period;
      mach_wait_until(next);
    }
  }];
  thread.qualityOfService = NSQualityOfServiceUserInteractive;
  [thread start];
  return YES;
}

- (BOOL)stopPlayout {
  _playing = NO;
  return YES;
}

// Receptor de pruebas: no emite nada.
- (BOOL)isRecordingInitialized { return _recordingInitialized; }
- (BOOL)initializeRecording { _recordingInitialized = YES; return YES; }
- (BOOL)isRecording { return _recording; }
- (BOOL)startRecording { _recording = YES; return YES; }
- (BOOL)stopRecording { _recording = NO; return YES; }

@end
