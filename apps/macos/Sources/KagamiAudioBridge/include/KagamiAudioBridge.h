#import <Foundation/Foundation.h>
#import <WebRTC/WebRTC.h>

NS_ASSUME_NONNULL_BEGIN

/// Dispositivo de audio "de entrada" para libwebrtc que, en vez de un
/// microfono, emite el PCM que le empuja ScreenCaptureKit (audio de sistema).
/// Formato fijo: Int16 intercalado, 48 kHz, estereo.
/// Buffer de jitter estereo Int16 a 48 kHz entre la fuente (que entrega a
/// rafagas y con su propio reloj) y libwebrtc (que tira de a 10 ms con el
/// reloj del sistema).
///
/// - No empieza a servir audio hasta acumular `targetFrames` (histeresis de
///   arranque); tras un vaciado vuelve a esperar ese nivel, en vez de
///   insertar huecos de silencio sueltos de 10 ms.
/// - La deriva entre relojes se absorbe consumiendo a una velocidad
///   1 ± 0,5 % (interpolacion lineal) segun el nivel filtrado del buffer.
/// - Solo recorta de golpe si se acumulan 4x el objetivo; queda contado.
NS_SWIFT_SENDABLE
@interface KGMJitterRing : NSObject
- (instancetype)initWithTargetFrames:(NSUInteger)targetFrames;
/// `legacy` reproduce el algoritmo de la 0.2.1 (sin colchon, ceros al faltar
/// datos); existe solo para medir antes/despues en `kagami-selftest`.
- (instancetype)initWithTargetFrames:(NSUInteger)targetFrames legacy:(BOOL)legacy NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;
/// Seguro desde cualquier hilo.
- (void)pushInterleavedInt16:(const int16_t *)samples frameCount:(NSUInteger)frameCount;
/// Rellena `out` con `frames` tramas. YES si hay audio real (aunque sea
/// parcial), NO si es silencio de espera.
- (BOOL)popChunk:(int16_t *)out frames:(NSUInteger)frames;
/// Vacia el buffer sin contarlo como underrun (mute, cambio de fuente).
- (void)reset;
/// Veces que se vacio con audio sonando (cada una es un corte audible).
@property(atomic, readonly) uint64_t underruns;
/// Recortes bruscos por exceso de acumulacion.
@property(atomic, readonly) uint64_t trims;
@property(atomic, readonly) uint64_t trimmedFrames;
/// Chunks de silencio servidos mientras se (re)llenaba el buffer.
@property(atomic, readonly) uint64_t silentChunks;
@property(atomic, readonly) NSUInteger bufferedFrames;
@property(atomic, readonly) BOOL isPrimed;
@end

NS_SWIFT_SENDABLE
@interface KGMSystemAudioDevice : NSObject

/// Con `muted` la entrada se descarta y libwebrtc recibe silencio.
@property(atomic, assign) BOOL muted;

/// Empuja `frameCount` tramas Int16 intercaladas de `channels` canales a
/// 48 kHz. Seguro desde cualquier hilo.
- (void)pushInterleavedInt16:(const int16_t *)samples
                  frameCount:(NSUInteger)frameCount
                    channels:(NSUInteger)channels;

/// Cuantas tramas se han entregado a libwebrtc (para diagnostico y tests).
@property(atomic, readonly) uint64_t deliveredFrames;

/// Vacia el buffer sin contarlo como corte (cambio de fuente, pausa).
- (void)resetBuffer;

/// Solo para `kagami-selftest`: vuelve al buffering de la 0.2.1 para comparar.
- (void)useLegacyBufferingForComparison;
/// Solo para `kagami-selftest`: reproduce el error de la 0.2.1 (pasar a
/// libwebrtc tramas en vez de elementos Int16), con el que solo llegaba la
/// mitad del audio al codificador.
- (void)useLegacyFrameCountForComparison;

/// Solo para pruebas: el bombeo propio (reloj, buffer, cadencia) entrega cada
/// chunk de 10 ms a `tap` en vez de a libwebrtc. Arranca el bombeo.
- (void)startStandaloneWithTap:(void (^)(const int16_t *chunk, NSUInteger frames))tap
    NS_SWIFT_NAME(startStandalone(tap:));
- (void)stopStandalone;

/// Contadores de diagnostico del buffer y del bombeo.
@property(atomic, readonly) uint64_t underruns;
@property(atomic, readonly) uint64_t trims;
@property(atomic, readonly) NSUInteger bufferedFrames;
/// Mayor intervalo (ms) entre dos entregas a libwebrtc y cuantas pasaron de 15 ms.
@property(atomic, readonly) double maxPumpGapMs;
@property(atomic, readonly) uint64_t latePumpTicks;
/// Resumen de contadores para logs y selftest.
@property(nonatomic, readonly) NSString *diagnosticsSummary;

@end

/// Dispositivo de audio de PRUEBAS para el lado receptor: en vez de altavoces
/// tira del audio decodificado cada 10 ms y lo guarda (Int16 estereo 48 kHz),
/// para analizarlo sin reproducirlo.
@interface KGMRecordingAudioDevice : NSObject
/// Copia de todo lo decodificado hasta ahora (Int16 intercalado, estereo).
@property(atomic, readonly) NSData *recordedSamples;
@end

/// Crea la fabrica de PeerConnection con el dispositivo de audio inyectado.
/// El protocolo RTCAudioDevice no viene en las cabeceras del binario
/// precompilado, por eso la conformancia vive en este target Objective-C.
RTC_OBJC_TYPE(RTCPeerConnectionFactory) *KGMMakePeerConnectionFactory(
    id<RTC_OBJC_TYPE(RTCVideoEncoderFactory)> encoderFactory,
    id<RTC_OBJC_TYPE(RTCVideoDecoderFactory)> decoderFactory,
    id audioDevice);

/// Envoltorio de setCodecPreferences:error: — Swift solo ve la variante
/// deprecada (misma firma tras importar), que no informa de errores.
BOOL KGMSetCodecPreferences(RTC_OBJC_TYPE(RTCRtpTransceiver) *transceiver,
                            NSArray<RTC_OBJC_TYPE(RTCRtpCodecCapability) *> *codecs,
                            NSError *_Nullable *_Nullable error);

NS_ASSUME_NONNULL_END
