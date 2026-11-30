#import "KagamiAudioBridge.h"

#import <AudioToolbox/AudioToolbox.h>
#import <mach/mach_time.h>

// Copia de sdk/objc/base/RTCAudioDevice.h de libwebrtc (BSD, The WebRTC
// project authors). Las cabeceras del binario de stasel/WebRTC solo
// declaran el protocolo hacia delante, aunque el binario lo implementa:
// los selectores se verificaron con `strings` sobre WebRTC.framework.
typedef OSStatus (^KGMGetPlayoutDataBlock)(
    AudioUnitRenderActionFlags *_Nonnull actionFlags,
    const AudioTimeStamp *_Nonnull timestamp, NSInteger inputBusNumber,
    UInt32 frameCount, AudioBufferList *_Nonnull outputData);

typedef OSStatus (^KGMRenderRecordedDataBlock)(
    AudioUnitRenderActionFlags *_Nonnull actionFlags,
    const AudioTimeStamp *_Nonnull timestamp, NSInteger inputBusNumber,
    UInt32 frameCount, AudioBufferList *_Nonnull inputData,
    void *_Nullable renderContext);

typedef OSStatus (^KGMDeliverRecordedDataBlock)(
    AudioUnitRenderActionFlags *_Nonnull actionFlags,
    const AudioTimeStamp *_Nonnull timestamp, NSInteger inputBusNumber,
    UInt32 frameCount, const AudioBufferList *_Nullable inputData,
    void *_Nullable renderContext,
    NS_NOESCAPE KGMRenderRecordedDataBlock _Nullable renderBlock);

@protocol RTCAudioDeviceDelegate <NSObject>
@property(readonly, nonnull) KGMGetPlayoutDataBlock getPlayoutData;
@property(readonly, nonnull) KGMDeliverRecordedDataBlock deliverRecordedData;
@property(readonly) double preferredInputSampleRate;
@property(readonly) NSTimeInterval preferredInputIOBufferDuration;
@property(readonly) double preferredOutputSampleRate;
@property(readonly) NSTimeInterval preferredOutputIOBufferDuration;
- (void)notifyAudioInputParametersChange;
- (void)notifyAudioOutputParametersChange;
- (void)notifyAudioInputInterrupted;
- (void)notifyAudioOutputInterrupted;
- (void)dispatchAsync:(dispatch_block_t)block;
- (void)dispatchSync:(dispatch_block_t)block;
@end

@protocol RTCAudioDevice <NSObject>
@property(readonly) double deviceInputSampleRate;
@property(readonly) NSTimeInterval inputIOBufferDuration;
@property(readonly) NSInteger inputNumberOfChannels;
@property(readonly) NSTimeInterval inputLatency;
@property(readonly) double deviceOutputSampleRate;
@property(readonly) NSTimeInterval outputIOBufferDuration;
@property(readonly) NSInteger outputNumberOfChannels;
@property(readonly) NSTimeInterval outputLatency;
@property(readonly) BOOL isInitialized;
- (BOOL)initializeWithDelegate:(id<RTCAudioDeviceDelegate>)delegate;
- (BOOL)terminateDevice;
@property(readonly) BOOL isPlayoutInitialized;
- (BOOL)initializePlayout;
@property(readonly) BOOL isPlaying;
- (BOOL)startPlayout;
- (BOOL)stopPlayout;
@property(readonly) BOOL isRecordingInitialized;
- (BOOL)initializeRecording;
@property(readonly) BOOL isRecording;
- (BOOL)startRecording;
- (BOOL)stopRecording;
@end

// 48 kHz estereo, tramas de 10 ms (lo que espera el AudioDeviceBuffer).
static const NSUInteger kChannels = 2;
static const NSUInteger kFramesPer10ms = 480;
// Un segundo de margen; por encima de ~100 ms acumulados se recorta para
// no acumular latencia si ScreenCaptureKit va por delante del reloj.
static const NSUInteger kRingFrames = 48000;
static const NSUInteger kMaxBufferedFrames = 4800;
static const NSUInteger kTrimToFrames = 1920;

@interface KGMSystemAudioDevice () <RTCAudioDevice> {
  NSLock *_lock;
  int16_t *_ring;
  NSUInteger _ringRead;
  NSUInteger _ringCount;
  id<RTCAudioDeviceDelegate> _delegate;
  dispatch_queue_t _pumpQueue;
  dispatch_source_t _timer;
  Float64 _sampleTime;
  BOOL _initialized;
  BOOL _playoutInitialized;
  BOOL _playing;
  BOOL _recordingInitialized;
  BOOL _recording;
  volatile int64_t _delivered;
}
@end

@implementation KGMSystemAudioDevice

- (instancetype)init {
  if ((self = [super init])) {
    _lock = [NSLock new];
    _ring = calloc(kRingFrames * kChannels, sizeof(int16_t));
    _pumpQueue = dispatch_queue_create(
        "es.kagami.mac.audio-pump",
        dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0));
  }
  return self;
}

- (void)dealloc {
  free(_ring);
}

#pragma mark - Entrada desde ScreenCaptureKit

- (void)pushInterleavedInt16:(const int16_t *)samples
                  frameCount:(NSUInteger)frameCount
                    channels:(NSUInteger)channels {
  if (self.muted || channels == 0 || frameCount == 0) return;
  [_lock lock];
  for (NSUInteger i = 0; i < frameCount; i++) {
    if (_ringCount == kRingFrames) {  // lleno: se descarta lo mas viejo
      _ringRead = (_ringRead + 1) % kRingFrames;
      _ringCount--;
    }
    NSUInteger write = (_ringRead + _ringCount) % kRingFrames;
    int16_t left = samples[i * channels];
    int16_t right = channels > 1 ? samples[i * channels + 1] : left;
    _ring[write * kChannels] = left;
    _ring[write * kChannels + 1] = right;
    _ringCount++;
  }
  [_lock unlock];
}

// Rellena `out` con 480 tramas; silencio si no hay datos suficientes.
- (void)popChunk:(int16_t *)out {
  [_lock lock];
  if (_ringCount > kMaxBufferedFrames) {
    NSUInteger drop = _ringCount - kTrimToFrames;
    _ringRead = (_ringRead + drop) % kRingFrames;
    _ringCount -= drop;
  }
  NSUInteger available = MIN(_ringCount, kFramesPer10ms);
  for (NSUInteger i = 0; i < available; i++) {
    NSUInteger read = (_ringRead + i) % kRingFrames;
    out[i * kChannels] = _ring[read * kChannels];
    out[i * kChannels + 1] = _ring[read * kChannels + 1];
  }
  _ringRead = (_ringRead + available) % kRingFrames;
  _ringCount -= available;
  [_lock unlock];
  if (available < kFramesPer10ms) {
    memset(out + available * kChannels, 0, (kFramesPer10ms - available) * kChannels * sizeof(int16_t));
  }
}

#pragma mark - Bombeo hacia libwebrtc

- (void)startPump {
  _timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _pumpQueue);
  dispatch_source_set_timer(_timer, dispatch_time(DISPATCH_TIME_NOW, 0), 10 * NSEC_PER_MSEC, 1 * NSEC_PER_MSEC);
  __weak KGMSystemAudioDevice *weakSelf = self;
  dispatch_source_set_event_handler(_timer, ^{ [weakSelf deliverChunk]; });
  dispatch_resume(_timer);
}

- (void)stopPump {
  if (_timer) {
    dispatch_source_cancel(_timer);
    _timer = nil;
  }
}

- (void)deliverChunk {
  id<RTCAudioDeviceDelegate> delegate = _delegate;
  if (!delegate || !_recording) return;
  int16_t chunk[480 * 2];
  [self popChunk:chunk];

  AudioBufferList list;
  list.mNumberBuffers = 1;
  list.mBuffers[0].mNumberChannels = (UInt32)kChannels;
  list.mBuffers[0].mDataByteSize = (UInt32)sizeof(chunk);
  list.mBuffers[0].mData = chunk;

  AudioUnitRenderActionFlags flags = 0;
  AudioTimeStamp stamp;
  memset(&stamp, 0, sizeof(stamp));
  stamp.mSampleTime = _sampleTime;
  stamp.mHostTime = mach_absolute_time();
  stamp.mFlags = kAudioTimeStampSampleTimeValid | kAudioTimeStampHostTimeValid;
  _sampleTime += kFramesPer10ms;

  OSStatus status = delegate.deliverRecordedData(&flags, &stamp, 1, (UInt32)kFramesPer10ms, &list, NULL, nil);
  if (status == noErr) {
    __atomic_fetch_add(&_delivered, (int64_t)kFramesPer10ms, __ATOMIC_RELAXED);
  }
}

- (uint64_t)deliveredFrames {
  return (uint64_t)__atomic_load_n(&_delivered, __ATOMIC_RELAXED);
}

#pragma mark - RTCAudioDevice

- (double)deviceInputSampleRate { return 48000.0; }
- (NSTimeInterval)inputIOBufferDuration { return 0.01; }
- (NSInteger)inputNumberOfChannels { return (NSInteger)kChannels; }
- (NSTimeInterval)inputLatency { return 0.0; }
- (double)deviceOutputSampleRate { return 48000.0; }
- (NSTimeInterval)outputIOBufferDuration { return 0.01; }
- (NSInteger)outputNumberOfChannels { return (NSInteger)kChannels; }
- (NSTimeInterval)outputLatency { return 0.0; }
- (BOOL)isInitialized { return _initialized; }

- (BOOL)initializeWithDelegate:(id<RTCAudioDeviceDelegate>)delegate {
  _delegate = delegate;
  _initialized = YES;
  return YES;
}

- (BOOL)terminateDevice {
  [self stopPump];
  _recording = NO;
  _playing = NO;
  _delegate = nil;
  _initialized = NO;
  return YES;
}

// Solo emitimos: el playout existe porque el ADM lo exige, pero nunca se
// llama a getPlayoutData (no hay pista remota que reproducir).
- (BOOL)isPlayoutInitialized { return _playoutInitialized; }
- (BOOL)initializePlayout { _playoutInitialized = YES; return YES; }
- (BOOL)isPlaying { return _playing; }
- (BOOL)startPlayout { _playing = YES; return YES; }
- (BOOL)stopPlayout { _playing = NO; return YES; }

- (BOOL)isRecordingInitialized { return _recordingInitialized; }
- (BOOL)initializeRecording { _recordingInitialized = YES; return YES; }
- (BOOL)isRecording { return _recording; }

- (BOOL)startRecording {
  if (_recording) return YES;
  _recording = YES;
  [self startPump];
  return YES;
}

- (BOOL)stopRecording {
  _recording = NO;
  [self stopPump];
  return YES;
}

@end

RTC_OBJC_TYPE(RTCPeerConnectionFactory) *KGMMakePeerConnectionFactory(
    id<RTC_OBJC_TYPE(RTCVideoEncoderFactory)> encoderFactory,
    id<RTC_OBJC_TYPE(RTCVideoDecoderFactory)> decoderFactory,
    KGMSystemAudioDevice *audioDevice) {
  return [[RTC_OBJC_TYPE(RTCPeerConnectionFactory) alloc]
      initWithEncoderFactory:encoderFactory
              decoderFactory:decoderFactory
                 audioDevice:(id<RTCAudioDevice>)audioDevice];
}

BOOL KGMSetCodecPreferences(RTC_OBJC_TYPE(RTCRtpTransceiver) *transceiver,
                            NSArray<RTC_OBJC_TYPE(RTCRtpCodecCapability) *> *codecs,
                            NSError **error) {
  return [transceiver setCodecPreferences:codecs error:error];
}
