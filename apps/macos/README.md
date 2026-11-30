# kagami para Mac

Emisor nativo de kagami para macOS: una app de barra de menus (sin icono en el
Dock) que comparte pantalla, ventana o app, con audio del sistema, a una tele que
tenga abierta la web de kagami. Se comporta como un emisor mas del protocolo:
**la tele y el server no cambian**.

Por que nativo: el cuello de botella medido en el emisor web era la codificacion
VP8 **por software** de frames de tamaño Retina. Aqui la captura es
ScreenCaptureKit, el H.264 sale por hardware (VideoToolbox) y se puede añadir una
pantalla virtual para usar la tele como monitor extra.

## Requisitos

- macOS 14 o posterior (objetivo de despliegue); desarrollado con Xcode 27.2 / Swift 6.4.
- Un server de kagami accesible, y la tele con la web abierta mostrando el codigo.

## Compilar y ejecutar

```sh
cd apps/macos
swift build                     # debug, sin warnings con concurrencia estricta de Swift 6
swift test                      # tests unitarios de KagamiCore
./scripts/build-app.sh          # release -> build/kagami.app (firma ad-hoc)
open build/kagami.app
```

`build-app.sh` ensambla `kagami.app` con `Info.plist` (`LSUIElement`, bundle id
`es.kagami.mac` — **placeholder**, `NSScreenCaptureUsageDescription`, minimo macOS
14), embebe `WebRTC.framework` (se enlaza dinamicamente, hay que llevarlo dentro
del bundle) y lo firma. Si existe el certificado local de `scripts/setup-signing.sh`
(ejecutalo una vez), firma con el; si no, cae a ad-hoc (`codesign -s -`) con un aviso.
Sin hardened runtime (uso local). El bundle se ensambla en un directorio temporal
y se copia a `build/` (o a `$KAGAMI_OUT_DIR`): si el repo vive en una carpeta
sincronizada (iCloud/File Provider), el sistema pega xattr a los directorios del
bundle y `codesign` los rechaza.

La primera vez: **Ajustes** → dirección del server (la misma que abres en la tele,
p. ej. `https://kagami.example.lan`; sin esquema se asume https). Se guarda en
`UserDefaults`.

### Permiso de Grabacion de pantalla

Al primer "Conectar" macOS pide **Grabacion de pantalla y audio del sistema** para
kagami (Ajustes del Sistema → Privacidad y seguridad). Tras concederlo hay que
**reabrir la app** (macOS no aplica el permiso a un proceso que ya estaba
arrancado). Si falta, el menu muestra el aviso y un atajo a ese panel.

**Por que hace falta `setup-signing.sh`.** TCC ata el permiso al *requisito
designado* de la firma, no al nombre de la app. Con firma ad-hoc ese requisito es
el cdhash del binario, distinto en cada compilacion: tras reinstalar, "kagami"
sigue marcado en Ajustes pero el permiso no vale para el binario nuevo (visto en
real con la 0.2.0). Firmada con el certificado local, el requisito es
`identifier "es.kagami.mac" and certificate leaf = H"…"`, identico entre builds.
Para limpiar una concesion antigua: `tccutil reset All es.kagami.mac`, reabrir y
conceder de nuevo. El certificado vive en un llavero dedicado en
`~/Library/Application Support/kagami-signing/` y no es de confianza del sistema:
no evita el aviso de Gatekeeper de una descarga (eso requiere Developer ID y
notarizacion).

## Uso

1. En la tele: abrir kagami y pedir el codigo (4 caracteres).
2. Menu → **Connect to TV…** → teclear el codigo (se pasa a mayusculas y solo
   admite el alfabeto de la tele, `234679ACDEFGHJKMNPQRTUVWXYZ`).
3. Lo compartido se cambia en vivo desde **Share**, sin reconectar.

Los codigos los crea la tele y son de un solo uso: no hay "recordar tele".
Una mejora futura seria una **vinculacion persistente** (el server recordaria una
tele y la ofreceria en el menu sin teclear codigo). Requiere cambios de server y
de SPECS, y no se ha implementado aqui.

### Estructura del menu

```
<estado>   Sin conexion / Conectando con la sala XXXX… / Compartiendo en la sala XXXX
<stats>    H264 · VideoToolbox · 1920x1080 · 30 fps · 5200 kbps   (solo compartiendo)
──────────
Connect to TV…            (Cancel | Pause/Resume + Stop sharing, segun el estado)
──────────
Share ▸    pantallas fisicas (una marcada)
           Extra screen (virtual)        interruptor
           Choose window or app…         selector del sistema (SCContentSharingPicker)
Quality ▸  Mode: Movie | Desktop
           Resolution: 720p | 1080p | Native (up to 1440p)    (fija durante la sesion)
           Bitrate ceiling: Automatic | 2.5 | 5 | 8 | 12 Mbps  (en vivo)
           Codec: H.264 (hardware) | VP8 (software)            (fijo durante la sesion)
Include system audio      interruptor (en vivo)
──────────
Open kagami in browser · Settings… (servidor, abrir al iniciar sesion) · Quit kagami
```

UI en ingles con traduccion al español en `Resources/es.lproj/Localizable.strings`
(las claves son el texto en ingles). El menu es un `NSStatusItem` + `NSMenu` (`StatusMenuController`):
se construye una vez y los cambios de estado mutan los items en su sitio, porque
reconstruirlo con un submenu abierto lo cierra; el campo del codigo vive en una ventana aparte porque un menu
no admite campos de texto. **Atajo global**: no implementado (sin dependencias
nuevas; queda como mejora).

## Arquitectura

```
Package.swift
Sources/
  KagamiCore/        sin WebRTC ni UI; todo lo testeable
    Protocol.swift           modelos Codable, espejo de packages/shared/src/schemas.ts (UN fichero)
    SignalingClient.swift    URLSessionWebSocketTask: ping, backoff, AsyncStream de eventos
    SessionStateMachine.swift  reductor puro: idle → connecting → negotiating → sharing/paused → ended/failed
    QualitySettings.swift    modo, resolucion, bitrate, codec (equivalentes de quality/resolution/codec.ts)
    SDPTools.swift           Opus estereo 128 kbps (port de audioQuality.ts)
    ServerEndpoint.swift     direccion del server → wss://…/ws
  KagamiAudioBridge/ Objective-C: dispositivo de audio de libwebrtc alimentado por SCK
  KagamiMedia/       ScreenCaptureKit + WebRTC + orquestacion
    SenderSession.swift      @Observable: une señalizacion, captura y WebRTC; es lo que lee la UI
    MediaEngine.swift        fabrica libwebrtc, MirrorPeer (codecs, parametros, ICE, stats)
    ScreenCapture.swift      SCStream de tamaño fijo, updateContentFilter, selector del sistema
    EncoderFactory.swift     nivel H.264 (ver abajo)
  KagamiUI/          menu de barra (AppKit), ventanas SwiftUI y delegado; testeable
  KagamiMac/         ejecutable minimo que arranca KagamiUI
  kagami-smoke/      cliente de humo de señalizacion (solo verificacion)
  kagami-selftest/   prueba en proceso de la tuberia de medios (solo verificacion)
Packages/KagamiVirtualDisplay/   pantalla virtual (otro paquete; esta app solo consume su contrato)
```

Decisiones que reproducen las reglas del emisor web:

- **Solo H.264 o VP8**, nunca VP9/AV1: `setCodecPreferences` con H.264+VP8 (+rtx/red/fec).
  Por defecto H.264 primero (por hardware) y VP8 de respaldo. Dentro de H.264, los
  perfiles baseline van primero. Ojo: `docs/webrtc-codec.md` documenta que **en la LG
  H.264 anula los modos de aspecto** (plano de video por hardware); si importa,
  elegir VP8 en Quality ▸ Codec. Los stats del menu muestran el codec **realmente**
  negociado y el encoder (`VideoToolbox` o `libvpx`).
- **Resolucion fija**: el lienzo (720p/1080p/nativa con tope 1440p, siempre **16:9**,
  que es lo que es la tele) se calcula una vez al conectar. `degradationPreference =
  maintain-resolution`, `scaleResolutionDownBy = 1`, `RTCVideoSource.adaptOutputFormat`
  al tamaño del lienzo. Cambiar de fuente solo hace `SCStream.updateContentFilter`; con
  `scalesToFit` + `preservesAspectRatio` + fondo negro, una fuente de otra proporcion
  (p. ej. un portatil 16:10) se mete con bandas dentro del mismo lienzo. Nunca se
  renegocia la resolucion.
- **Solo candidatos host**, `iceServers` vacio. TLS lo valida el sistema (CA interna
  en el llavero).
- **Opus estereo 128 kbps** retocando el `a=fmtp` del SDP (misma funcion y mismos
  parametros que `audioQuality.ts`) y techo de 128 kbps en el sender.
- **Recuperacion de red** como el web: 3 s de gracia ante `disconnected`, ICE restart
  sobre la misma `RTCPeerConnection` (hasta 3, cada 10 s) y, como ultimo recurso,
  reconstruir la conexion. Si la tele manda `restart-ice` (decodificador atascado) se
  reconstruye la conexion y se re-ofrece.
- **Reconexion de la señalizacion** (SPECS §6.1, como `useSignaling.ts`): el server
  guarda el hueco del emisor 60 s tras un cierre **no limpio** y solo `resume-room`
  con el `resumeToken` (que llega en `room-joined`) lo recupera. `SignalingClient`:
  - `ping` de aplicacion cada 10 s; 25 s sin recibir nada = socket muerto.
  - Ante un corte, reconecta con backoff exponencial (0,5 s → 5 s, ±25 %) hasta 75 s y
    manda `resume-room`; mientras se reanuda solo sale `leave` (el resto se descarta).
  - Con `room-resumed` (o `peer-resumed`) la sesion repite un **ICE restart** sobre la
    misma `RTCPeerConnection` solo si ICE no esta conectado (misma politica que el web).
    Si no hay token (server antiguo) o la reanudacion falla, la sesion termina.
  - `peer-disconnected` → la linea de estado dice "TV reconnecting…" y vuelve a
    "Sharing" con `peer-resumed`.
  - **Cierre**: Stop y Quit mandan `leave` y cierran con 1000 (Quit usa
    `applicationShouldTerminate` → `.terminateLater`).
  - **Hallazgo medido**: `URLSessionWebSocketTask.cancel()` a secas envia un cierre sin
    codigo (**1005**) y `.goingAway` un 1001; el server toma ambos por salida deliberada y
    mata la sala. 1006 no se puede enviar (el server lo rechaza como trama invalida).
    Los cortes propios se cierran con **1011**, que no esta entre los limpios. Una caida
    de red real no envia nada y el server la ve como 1006.
  - **Modo pelicula**: antes de la oferta se envia `set-jitter-target` con 400 ms (0 en
    escritorio), como el web.
- **Modo**: Movie = techo 8 Mbps y sin cursor; Desktop = 5 Mbps y con cursor; ambos 30 fps.
  El bitrate se puede fijar aparte.
- **Pausa**: se detiene SCStream y se silencia el audio, sin renegociar; la tele se
  queda con el ultimo frame.

### Desviaciones y hallazgos tecnicos

1. **Audio del sistema dentro de libwebrtc.** El binario de `stasel/WebRTC` implementa
   el protocolo `RTCAudioDevice` (inyeccion de dispositivo de audio) pero **no incluye
   su cabecera**: Swift no puede conformarlo. `KagamiAudioBridge` declara el protocolo
   (copia del de libwebrtc; selectores verificados con `strings` sobre el framework) y
   expone `KGMSystemAudioDevice`, que recibe el PCM de SCK (Float32 → Int16 estereo
   48 kHz) y lo entrega a libwebrtc en bloques de 10 ms. Es una dependencia
   estructural del layout interno del binario: **al subir de version de WebRTC hay que
   volver a pasar `kagami-selftest`**. Version fijada: `158.0.0` (exacta).
2. **Nivel H.264.** libwebrtc anuncia nivel 3.1; a ese nivel VideoToolbox limita 1080p a
   13 fps, el encoder falla con `-12902` al pedirle 30 y libwebrtc **cae en silencio a
   VP8 por software**. `EncoderFactory.swift` sube el nivel a 4.2 (5.1 si el lienzo
   supera 1080p), tanto en lo anunciado como al crear el encoder (la respuesta de la
   tele suele traer `42e01f` para su lado de recepcion). Medido con `kagami-selftest`.
3. **Sin recorte adaptativo al `availableOutgoingBitrate`** (el web recorta a 85 %): en
   nativo el estimador de ancho de banda de libwebrtc ya lo hace, y recortar sobre su
   propia estimacion tiende a un trinquete a la baja. Se fija el bitrate de arranque
   en la mitad del techo para no pasar segundos a baja calidad en LAN.
4. **Pantalla estatica**: SCK solo entrega frames cuando algo cambia (~1 fps o menos en
   un escritorio quieto). La tele lo tolera (`stallWatch.ts` no cuenta "sin bytes
   nuevos" como atasco); se vio en la prueba con captura real.
5. **Protocolo**: `Protocol.swift` esta sincronizado con `schemas.ts` incluido SPECS §6.1
   (`resume-room`, `ping`, `set-jitter-target`, `resumeToken`, `room-resumed`,
   `peer-disconnected`, `peer-resumed`, `pong`). Un tipo de servidor desconocido cae en
   `.unknown` sin romper nada, pero **los mensajes de cliente nuevos hay que añadirlos a
   `ClientMessage`**.

### Pantalla virtual ("extra screen") — aviso sobre API privada

`Packages/KagamiVirtualDisplay` crea la pantalla con `CGVirtualDisplay`, una **API
privada de macOS**, sin documentar ni garantizada entre versiones: puede romperse con
una actualizacion del sistema y no es apta para la Mac App Store. La app solo depende
del contrato publico del paquete y consulta `VirtualDisplay.isSupported`: si es `false`
(o la creacion falla) el menu lo avisa con un mensaje y no pasa nada mas. La pantalla
existe mientras viva el objeto; al desactivar el interruptor, primero se mueve la
captura a una pantalla fisica y luego se libera. La app **nunca llama a
`apply(mode:)`**: un cambio de modo a mitad de sesion congelaria el decodificador de
la tele. Al activarla se busca la `SCDisplay` por `displayID` refrescando
`SCShareableContent` hasta 10 veces. Ojo: una pantalla virtual vacia no emite frames
(SCK solo envia cuando algo cambia) hasta que se arrastra algo a ella.

## Verificado y pendiente

Verificado en este Mac (macOS 27, Xcode 27.2):

| Comprobacion | Resultado |
|---|---|
| `swift build` (limpio) | sin warnings ni errores, Swift 6 con concurrencia estricta |
| `swift test` | 46 tests: JSON de cada mensaje contra `schemas.ts`, alfabeto/longitud/normalizacion del codigo, todas las transiciones de la maquina de estados (incluida la reanudacion: corte, reanudar, pausa que sobrevive, tele reconectando), mensajes de SPECS §6.1, backoff, URLs del server, ajustes, SDP de Opus estereo |
| `scripts/build-app.sh` | produce `build/kagami.app`, firma valida, `WebRTC.framework` embebido; la app arranca y se queda viva |
| `scripts/smoke-signaling.sh` | server **real** en puerto temporal + "pantalla" Node: `room-joined`, oferta y `ice` relayados, codigo inexistente → `room-not-found`; **corte anormal del socket del emisor, reconexion y `resume-room` de la misma sala** (la pantalla ve `peer-disconnected` y `peer-resumed`, y contesta a la nueva oferta); server parado al terminar |
| `kagami-selftest` | emisor real → receptor libwebrtc en el mismo proceso, frames y seno sinteticos: H.264 por **VideoToolbox** y VP8, 1920×1080 a 30 fps, VP9/AV1 ausentes de la oferta, Opus estereo, **el audio inyectado llega** (energia > 0), el ICE restart no corta el flujo |
| `scripts/smoke-e2e-web.sh [h264\|vp8]` | `SenderSession` real → server real → **web de la tele real en Chromium**: sesion en `sharing`, `<video>` 1920×1080 con tiempo avanzando, con H.264 (VideoToolbox) y con VP8 |
| `scripts/smoke-e2e-web.sh vp8 --drop-at 5` | lo mismo cortando la señalizacion a los 5 s: la sesion vuelve a `sharing` y la tele sigue mostrando video |
| `kagami-selftest --virtual-display` | crea la pantalla virtual 1920×1080, la localiza por `displayID` en `SCShareableContent`, captura 26–35 frames de 1920×1080 y la libera (deja de listarse) |
| `scripts/smoke-e2e-web.sh h264 --real-capture --extra-screen` | pantalla virtual compartida de extremo a extremo hasta la tele de Chromium (llega 1920×1080; vacia, sin frames nuevos) |
| `scripts/smoke-e2e-web.sh h264 --real-capture` | lo mismo con **ScreenCaptureKit real** (el Mac tenia el permiso): la tele de Chromium recibe 1920×1080 |

`smoke-signaling.sh` y `smoke-e2e-web.sh` usan el build de `apps/server/dist` y
`apps/web/dist` ya existentes, y necesitan un Node 22 funcional (`NODE=/ruta/node`).

**No verificado — pendiente de la tele fisica (LG)**: que decodifique este H.264
(nivel 4.2, baseline) o VP8 de este emisor, la fluidez y la latencia reales, que la
tele acepte la re-oferta tras un ICE restart, y el comportamiento de los modos de
aspecto con H.264 (ver `docs/webrtc-codec.md`).

**Sin verificar en absoluto** (no automatizable aqui): la UI de la barra de menus en
pantalla (se compila y arranca, pero nadie la ha mirado), el selector del sistema
(`SCContentSharingPicker`), el cambio de fuente en vivo con varias pantallas, `peer-disconnected` en la linea de estado (solo probada la maquina de estados), el audio
de sistema capturado de verdad por SCK (la inyeccion de audio si esta probada con PCM
sintetico), la UI de la pantalla virtual (el interruptor del menu; el paquete y su captura si estan probados), el Quit con `leave` (compila, no se ha ejercitado la salida real), abrir al iniciar
sesion (`SMAppService` solo funciona bien con el `.app` instalado) y el rendimiento
de captura a resolucion nativa.
