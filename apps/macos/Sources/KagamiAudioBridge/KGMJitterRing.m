#import "KagamiAudioBridge.h"

#import <os/lock.h>

enum { kChannelCount = 2 };
// Dos segundos de capacidad: por encima se descarta lo mas viejo.
static const NSUInteger kCapacityFrames = 48000 * 2;
// Ajuste maximo de velocidad de consumo (±0,5 %, ~8 cents, sin saltos): cubre
// de sobra la deriva entre el reloj de la fuente y el del sistema (medida
// hasta 0,2 % con ScreenCaptureKit) y el tono apenas se mueve.
static const double kMaxRateAdjust = 0.005;
// El nivel se filtra (~1 s) para que el control siga a la deriva y no al
// diente de sierra que produce la llegada a rafagas.
static const double kLevelSmoothing = 0.01;
// Rampa en los bordes de un corte (underrun/reinicio) para evitar el clic.
static const NSUInteger kFadeFrames = 192;

@implementation KGMJitterRing {
  os_unfair_lock _lock;
  int16_t *_samples;
  NSUInteger _readIndex;
  NSUInteger _count;
  double _frac;
  BOOL _primed;
  BOOL _fadeIn;
  double _avgLevel;
  NSUInteger _targetFrames;
  NSUInteger _maxFrames;
  BOOL _legacy;
  uint64_t _underruns;
  uint64_t _trims;
  uint64_t _trimmedFrames;
  uint64_t _silentChunks;
}

- (instancetype)initWithTargetFrames:(NSUInteger)targetFrames {
  return [self initWithTargetFrames:targetFrames legacy:NO];
}

- (instancetype)initWithTargetFrames:(NSUInteger)targetFrames legacy:(BOOL)legacy {
  if ((self = [super init])) {
    _legacy = legacy;
    _lock = OS_UNFAIR_LOCK_INIT;
    _samples = calloc(kCapacityFrames * kChannelCount, sizeof(int16_t));
    _targetFrames = targetFrames;
    _maxFrames = targetFrames * 4;
  }
  return self;
}

- (void)dealloc {
  free(_samples);
}

- (void)pushInterleavedInt16:(const int16_t *)samples frameCount:(NSUInteger)frameCount {
  if (frameCount == 0) return;
  if (frameCount > kCapacityFrames) {
    samples += (frameCount - kCapacityFrames) * kChannelCount;
    frameCount = kCapacityFrames;
  }
  os_unfair_lock_lock(&_lock);
  if (_count + frameCount > kCapacityFrames) {
    NSUInteger drop = _count + frameCount - kCapacityFrames;
    _readIndex = (_readIndex + drop) % kCapacityFrames;
    _count -= drop;
    _trims++;
    _trimmedFrames += drop;
  }
  NSUInteger write = (_readIndex + _count) % kCapacityFrames;
  NSUInteger first = MIN(frameCount, kCapacityFrames - write);
  memcpy(_samples + write * kChannelCount, samples, first * kChannelCount * sizeof(int16_t));
  if (first < frameCount) {
    memcpy(_samples, samples + first * kChannelCount, (frameCount - first) * kChannelCount * sizeof(int16_t));
  }
  _count += frameCount;
  os_unfair_lock_unlock(&_lock);
}

- (BOOL)popChunk:(int16_t *)out frames:(NSUInteger)frames {
  os_unfair_lock_lock(&_lock);
  BOOL real = [self popLockedInto:out frames:frames];
  os_unfair_lock_unlock(&_lock);
  return real;
}

// Algoritmo de la 0.2.1, solo para comparar en kagami-selftest: sin colchon,
// rellena con ceros lo que falte y recorta de golpe por encima de 100 ms.
- (BOOL)popLegacyInto:(int16_t *)out frames:(NSUInteger)frames {
  if (_count > 4800) {
    NSUInteger drop = _count - 1920;
    _readIndex = (_readIndex + drop) % kCapacityFrames;
    _count -= drop;
    _trims++;
    _trimmedFrames += drop;
  }
  NSUInteger available = MIN(_count, frames);
  for (NSUInteger i = 0; i < available; i++) {
    NSUInteger read = (_readIndex + i) % kCapacityFrames;
    out[i * kChannelCount] = _samples[read * kChannelCount];
    out[i * kChannelCount + 1] = _samples[read * kChannelCount + 1];
  }
  _readIndex = (_readIndex + available) % kCapacityFrames;
  _count -= available;
  if (available < frames) {
    memset(out + available * kChannelCount, 0, (frames - available) * kChannelCount * sizeof(int16_t));
    _underruns++;
    if (available == 0) _silentChunks++;
  }
  return available == frames;
}

// Con el lock tomado.
- (BOOL)popLockedInto:(int16_t *)out frames:(NSUInteger)frames {
  if (_legacy) return [self popLegacyInto:out frames:frames];
  if (!_primed) {
    if (_count < _targetFrames) {
      memset(out, 0, frames * kChannelCount * sizeof(int16_t));
      _silentChunks++;
      return NO;
    }
    _primed = YES;
    _fadeIn = YES;
    _frac = 0;
    _avgLevel = (double)_count;
  }

  // Salvaguarda: si la fuente se adelanto mucho (p. ej. SCK volcando una
  // rafaga tras un bloqueo) se vuelve al nivel objetivo. Es el unico recorte
  // brusco y queda contado.
  if (_count > _maxFrames) {
    NSUInteger drop = _count - _targetFrames;
    _readIndex = (_readIndex + drop) % kCapacityFrames;
    _count -= drop;
    _trims++;
    _trimmedFrames += drop;
  }

  _avgLevel += kLevelSmoothing * ((double)_count - _avgLevel);
  double error = (_avgLevel - (double)_targetFrames) / ((double)_targetFrames * 0.25);
  double adjust = MAX(-1.0, MIN(1.0, error)) * kMaxRateAdjust;
  double ratio = 1.0 + adjust;

  double pos = _frac;
  NSUInteger produced = 0;
  for (NSUInteger i = 0; i < frames; i++) {
    NSUInteger index = (NSUInteger)pos;
    if (index + 1 >= _count) break;
    float t = (float)(pos - (double)index);
    NSUInteger a = (_readIndex + index) % kCapacityFrames;
    NSUInteger b = (a + 1) % kCapacityFrames;
    for (NSUInteger c = 0; c < kChannelCount; c++) {
      float x0 = _samples[a * kChannelCount + c];
      float x1 = _samples[b * kChannelCount + c];
      out[i * kChannelCount + c] = (int16_t)(x0 + (x1 - x0) * t);
    }
    pos += ratio;
    produced++;
  }

  BOOL underrun = produced < frames;
  if (_fadeIn) {
    NSUInteger n = MIN(produced, kFadeFrames);
    for (NSUInteger i = 0; i < n; i++) {
      float gain = (float)i / (float)kFadeFrames;
      for (NSUInteger c = 0; c < kChannelCount; c++) out[i * kChannelCount + c] = (int16_t)(out[i * kChannelCount + c] * gain);
    }
    _fadeIn = NO;
  }
  if (underrun) {
    NSUInteger n = MIN(produced, kFadeFrames);
    for (NSUInteger i = 0; i < n; i++) {
      float gain = (float)(n - 1 - i) / (float)n;
      NSUInteger frame = produced - n + i;
      for (NSUInteger c = 0; c < kChannelCount; c++) out[frame * kChannelCount + c] = (int16_t)(out[frame * kChannelCount + c] * gain);
    }
    memset(out + produced * kChannelCount, 0, (frames - produced) * kChannelCount * sizeof(int16_t));
    _underruns++;
    _primed = NO;
    _readIndex = (_readIndex + _count) % kCapacityFrames;
    _count = 0;
    _frac = 0;
    return produced > 0;
  }

  NSUInteger consumed = (NSUInteger)pos;
  _frac = pos - (double)consumed;
  _readIndex = (_readIndex + consumed) % kCapacityFrames;
  _count -= consumed;
  return YES;
}

- (void)reset {
  os_unfair_lock_lock(&_lock);
  _readIndex = 0;
  _count = 0;
  _frac = 0;
  _primed = NO;
  os_unfair_lock_unlock(&_lock);
}

- (uint64_t)underruns {
  os_unfair_lock_lock(&_lock);
  uint64_t value = _underruns;
  os_unfair_lock_unlock(&_lock);
  return value;
}

- (uint64_t)trims {
  os_unfair_lock_lock(&_lock);
  uint64_t value = _trims;
  os_unfair_lock_unlock(&_lock);
  return value;
}

- (uint64_t)trimmedFrames {
  os_unfair_lock_lock(&_lock);
  uint64_t value = _trimmedFrames;
  os_unfair_lock_unlock(&_lock);
  return value;
}

- (uint64_t)silentChunks {
  os_unfair_lock_lock(&_lock);
  uint64_t value = _silentChunks;
  os_unfair_lock_unlock(&_lock);
  return value;
}

- (NSUInteger)bufferedFrames {
  os_unfair_lock_lock(&_lock);
  NSUInteger value = _count;
  os_unfair_lock_unlock(&_lock);
  return value;
}

- (BOOL)isPrimed {
  os_unfair_lock_lock(&_lock);
  BOOL value = _primed;
  os_unfair_lock_unlock(&_lock);
  return value;
}

@end
