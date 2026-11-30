#import <Foundation/Foundation.h>
#import <WebRTC/WebRTC.h>

NS_ASSUME_NONNULL_BEGIN

/// Dispositivo de audio "de entrada" para libwebrtc que, en vez de un
/// microfono, emite el PCM que le empuja ScreenCaptureKit (audio de sistema).
/// Formato fijo: Int16 intercalado, 48 kHz, estereo.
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

@end

/// Crea la fabrica de PeerConnection con el dispositivo de audio inyectado.
/// El protocolo RTCAudioDevice no viene en las cabeceras del binario
/// precompilado, por eso la conformancia vive en este target Objective-C.
RTC_OBJC_TYPE(RTCPeerConnectionFactory) *KGMMakePeerConnectionFactory(
    id<RTC_OBJC_TYPE(RTCVideoEncoderFactory)> encoderFactory,
    id<RTC_OBJC_TYPE(RTCVideoDecoderFactory)> decoderFactory,
    KGMSystemAudioDevice *audioDevice);

/// Envoltorio de setCodecPreferences:error: — Swift solo ve la variante
/// deprecada (misma firma tras importar), que no informa de errores.
BOOL KGMSetCodecPreferences(RTC_OBJC_TYPE(RTCRtpTransceiver) *transceiver,
                            NSArray<RTC_OBJC_TYPE(RTCRtpCodecCapability) *> *codecs,
                            NSError *_Nullable *_Nullable error);

NS_ASSUME_NONNULL_END
