#import "KagamiAudioBridge.h"
#import "KGMRTCAudioDevice.h"

#import <AudioToolbox/AudioToolbox.h>
#import <mach/mach_time.h>

// 48 kHz estereo, tramas de 10 ms (lo que espera el AudioDeviceBuffer).
static const NSUInteger kChannels = 2;
static const NSUInteger kFramesPer10ms = 480;
static const uint64_t kChunkNs = 10 * NSEC_PER_MSEC;
// 60 ms de colchon: ScreenCaptureKit entrega bloques de ~21 ms (1024
// tramas) con jitter; con menos, cada hueco de llegada se oye como un corte.
static const NSUInteger kTargetBufferFrames = 2880;
// Si el hilo del bombeo se retrasa mas de esto se reajusta el reloj en vez
// de soltar una rafaga de chunks.
static const uint64_t kMaxCatchUpChunks = 6;

@interface KGMSystemAudioDevice () <RTCAudioDevice> {
  KGMJitterRing *_ring;
  id<RTCAudioDeviceDelegate> _delegate;
  dispatch_queue_t _pumpQueue;
  dispatch_source_t _timer;
  Float64 _sampleTime;
  uint64_t _pumpStartNs;
  uint64_t _chunksDelivered;
  uint64_t _lastDeliveryNs;
  mach_timebase_info_data_t _timebase;
  BOOL _initialized;
  BOOL _playoutInitialized;
  BOOL _playing;
  BOOL _recordingInitialized;
  BOOL _recording;
  volatile int64_t _delivered;
  volatile uint64_t _latePumpTicks;
  volatile uint64_t _maxPumpGapNs;
  BOOL _muted;
  BOOL _legacyFrameCount;
  void (^_tap)(const int16_t *, NSUInteger);
}
@end

@implementation KGMSystemAudioDevice

- (BOOL)muted { return __atomic_load_n(&_muted, __ATOMIC_RELAXED); }

- (instancetype)init {
  if ((self = [super init])) {
    _ring = [[KGMJitterRing alloc] initWithTargetFrames:kTargetBufferFrames];
    mach_timebase_info(&_timebase);
    _pumpQueue = dispatch_queue_create(
        "es.kagami.mac.audio-pump",
        dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0));
  }
  return self;
}

- (void)setMuted:(BOOL)muted {
  __atomic_store_n(&_muted, muted, __ATOMIC_RELAXED);
  if (muted) [_ring reset];
}

#pragma mark - Entrada desde la fuente de audio

- (void)pushInterleavedInt16:(const int16_t *)samples
                  frameCount:(NSUInteger)frameCount
                    channels:(NSUInteger)channels {
  if (self.muted || channels == 0 || frameCount == 0) return;
  if (channels == kChannels) {
    [_ring pushInterleavedInt16:samples frameCount:frameCount];
    return;
  }
  // Mono (o mas de dos canales): se lleva a estereo con los dos primeros.
  int16_t *stereo = malloc(frameCount * kChannels * sizeof(int16_t));
  for (NSUInteger i = 0; i < frameCount; i++) {
    int16_t left = samples[i * channels];
    stereo[i * kChannels] = left;
    stereo[i * kChannels + 1] = channels > 1 ? samples[i * channels + 1] : left;
  }
  [_ring pushInterleavedInt16:stereo frameCount:frameCount];
  free(stereo);
}

- (void)resetBuffer { [_ring reset]; }

- (void)useLegacyBufferingForComparison {
  _ring = [[KGMJitterRing alloc] initWithTargetFrames:kTargetBufferFrames legacy:YES];
}

- (void)useLegacyFrameCountForComparison {
  _legacyFrameCount = YES;
}

- (void)startStandaloneWithTap:(void (^)(const int16_t *, NSUInteger))tap {
  _tap = [tap copy];
  _recording = YES;
  [self startPump];
}

- (void)stopStandalone {
  _recording = NO;
  [self stopPump];
  _tap = nil;
}

#pragma mark - Bombeo hacia libwebrtc

- (uint64_t)nowNs {
  return mach_absolute_time() * _timebase.numer / _timebase.denom;
}

- (void)startPump {
  _pumpStartNs = [self nowNs];
  _chunksDelivered = 0;
  _lastDeliveryNs = 0;
  _timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _pumpQueue);
  dispatch_source_set_timer(_timer, dispatch_time(DISPATCH_TIME_NOW, 0), 10 * NSEC_PER_MSEC, 1 * NSEC_PER_MSEC);
  __weak KGMSystemAudioDevice *weakSelf = self;
  dispatch_source_set_event_handler(_timer, ^{ [weakSelf pumpTick]; });
  dispatch_resume(_timer);
}

- (void)stopPump {
  if (_timer) {
    dispatch_source_cancel(_timer);
    _timer = nil;
  }
}

// libdispatch junta los disparos perdidos de un timer en uno solo, asi que
// contar un chunk por disparo comprimiria el audio bajo carga. Se entregan
// los chunks que el reloj monotono dice que ya tocan.
- (void)pumpTick {
  if ((!_delegate && !_tap) || !_recording) return;
  uint64_t elapsed = [self nowNs] - _pumpStartNs;
  uint64_t due = elapsed / kChunkNs + 1;
  if (due > _chunksDelivered + kMaxCatchUpChunks) {
    __atomic_fetch_add(&_latePumpTicks, 1, __ATOMIC_RELAXED);
    _chunksDelivered = due - 1;
  }
  while (_chunksDelivered < due) {
    _chunksDelivered++;
    [self deliverChunk];
  }
}

- (void)deliverChunk {
  id<RTCAudioDeviceDelegate> delegate = _delegate;
  if ((!delegate && !_tap) || !_recording) return;
  uint64_t now = [self nowNs];
  if (_lastDeliveryNs != 0) {
    uint64_t gap = now - _lastDeliveryNs;
    if (gap > _maxPumpGapNs) _maxPumpGapNs = gap;
    if (gap > 15 * NSEC_PER_MSEC) __atomic_fetch_add(&_latePumpTicks, 1, __ATOMIC_RELAXED);
  }
  _lastDeliveryNs = now;

  int16_t chunk[480 * 2];
  [_ring popChunk:chunk frames:kFramesPer10ms];
  if (_tap) {
    _tap(chunk, kFramesPer10ms);
    return;
  }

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

  // El ADM de libwebrtc (objc_audio_device) copia `frameCount` ELEMENTOS Int16
  // del buffer, no tramas: con estereo intercalado hay que pasar tramas x
  // canales. Pasando 480 solo llegaba al codificador la primera mitad de cada
  // chunk de 10 ms (5 ms de audio y 5 ms de hueco), de ahi el sonido robotico.
  UInt32 elements = _legacyFrameCount ? (UInt32)kFramesPer10ms : (UInt32)(kFramesPer10ms * kChannels);
  OSStatus status = delegate.deliverRecordedData(&flags, &stamp, 1, elements, &list, NULL, nil);
  if (status == noErr) {
    __atomic_fetch_add(&_delivered, (int64_t)kFramesPer10ms, __ATOMIC_RELAXED);
  }
}

- (uint64_t)deliveredFrames {
  return (uint64_t)__atomic_load_n(&_delivered, __ATOMIC_RELAXED);
}

- (uint64_t)underruns { return _ring.underruns; }
- (uint64_t)trims { return _ring.trims; }
- (NSUInteger)bufferedFrames { return _ring.bufferedFrames; }
- (double)maxPumpGapMs { return (double)__atomic_load_n(&_maxPumpGapNs, __ATOMIC_RELAXED) / 1e6; }
- (uint64_t)latePumpTicks { return __atomic_load_n(&_latePumpTicks, __ATOMIC_RELAXED); }

- (NSString *)diagnosticsSummary {
  return [NSString stringWithFormat:
      @"underruns=%llu trims=%llu (dropped %llu frames) silentChunks=%llu buffered=%lu frames, pump max gap=%.1f ms, late ticks=%llu",
      _ring.underruns, _ring.trims, _ring.trimmedFrames, _ring.silentChunks,
      (unsigned long)_ring.bufferedFrames, self.maxPumpGapMs, self.latePumpTicks];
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
    id audioDevice) {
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
