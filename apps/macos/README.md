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

### Silenciar el audio en este Mac

Con **Mute audio on this Mac** el sonido del sistema se oye solo en la tele. ScreenCaptureKit
captura despues del mezclador y no puede silenciar la salida, asi que mientras esta activo el
audio sale de un **process tap de Core Audio** (`SystemAudioTap`, macOS 14.2+): un tap global
privado con `muteBehavior = .mutedWhenTapped` dentro de un aggregate device privado, cuyo IOProc
convierte a Int16 estereo 48 kHz (`PCMConverter`) y empuja a `MediaSink`. El audio de SCK se
apaga (`systemAudioEnabled`) antes de arrancar el tap y viceversa: nunca suenan las dos fuentes.
Mientras el tap vive el Mac esta mudo, por eso `stop()` es idempotente y `SenderSession` lo llama
al pausar, parar, desconectar, fallar y salir; ademas el HAL destruye un tap privado si el proceso
muere. Pide el permiso **Grabacion de audio del sistema** (`NSAudioCaptureUsageDescription`); si esta
denegado (se consulta a TCC, sin API publica) o el tap falla, el menu avisa y se sigue compartiendo
con el audio de SCK sin silenciar. Desactivado en macOS < 14.2.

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
           Show cursor                   interruptor (en vivo; tambien en Ajustes)
Quality ▸  Mode: Movie | Desktop
           Resolution: 720p | 1080p | Native (up to 1440p)    (renegocia con una conexion nueva, ver abajo)
           Bitrate ceiling: Automatic | 2.5 | 5 | 8 | 12 Mbps  (en vivo)
           Codec: H.264 (hardware) | VP8 (software)            (renegocia con una conexion nueva)
Aspect ▸   Auto | Expanded | 16:9 | 4:3 | 21:9                (en vivo, en el origen)
Audio ▸    System audio (built-in) | No audio
           Mute audio on this Mac                              (solo con audio del sistema; macOS 14.2+; tambien en Ajustes)
           Input devices: BlackHole 2ch, interfaces…           (en vivo; se guarda la eleccion)
──────────
Open kagami in browser · Settings… (servidor, cursor, silenciar este Mac, abrir al iniciar sesion, version y actualizaciones) · Check for updates… / Update to X.Y.Z… · Quit kagami
```

UI en ingles con traduccion al español en `Resources/es.lproj/Localizable.strings`
(las claves son el texto en ingles). El menu es un `NSStatusItem` + `NSMenu` (`StatusMenuController`):
se construye una vez y los cambios de estado mutan los items en su sitio, porque
reconstruirlo con un submenu abierto lo cierra; el campo del codigo vive en una ventana aparte porque un menu
no admite campos de texto. **Atajo global**: no implementado (sin dependencias
nuevas; queda como mejora).

### Actualizaciones

La app se actualiza a si misma desde los releases de GitHub
(`FranParedesNavarrete/kagami`), sin Sparkle ni dependencias nuevas (Foundation,
AppKit, Security y CryptoKit). **Solo funciona desde la primera version que incluye este
boton**: las anteriores hay que actualizarlas a mano una vez.

- **Comprobacion**: al arrancar (con 5 s de margen) y cada 24 h, en silencio, mas
  **Check for updates…** en el menu y un boton en Ajustes (version actual y estado:
  al dia, disponible X.Y.Z, descargando %, error). Se consulta
  `GET /repos/…/releases?per_page=10` con `User-Agent: kagami-mac/<version>`; los
  pre-releases cuentan, los borradores no. Se elige el semver mas alto, posterior al actual,
  que tenga un asset `kagami-*.dmg`. Sin red es solo «no se pudo comprobar». La logica
  pura (semver, seleccion, linea `SHA-256:`) esta en `KagamiCore/UpdateCheck.swift`.
- **Nunca se instala solo**: si hay version nueva, el menu muestra **Update to X.Y.Z…** y
  Ajustes un boton **Update**; hasta pulsarlo no se descarga nada.
- **Instalacion** (`KagamiUI/Update/`): descarga el DMG a un temporal; si las notas del
  release llevan `SHA-256: <hex>` lo comprueba y aborta si no coincide (los releases
  antiguos sin esa linea se aceptan, pero pasan igualmente por la firma); lo monta con
  `hdiutil attach -nobrowse -readonly -noautoopen`; verifica el `kagami.app` con
  `SecStaticCodeCheckValidity` (todas las arquitecturas, estricto, codigo anidado) contra el
  **requisito designado de la app en ejecucion**, y comprueba bundle id y version esperada;
  lo copia con `ditto` a un directorio oculto `.kagami-update-*` junto al bundle actual (mismo
  volumen) y lo vuelve a verificar; desmonta el DMG. Si hay una sesion compartiendo, pide
  confirmacion (terminar la app cierra la emision).
- **Relevo**: la app lanza un `/bin/sh` desacoplado que espera a que su pid termine, mueve
  el bundle viejo a un nombre temporal, mueve el nuevo a su sitio (si falla, restaura el
  viejo), quita el xattr de cuarentena solo si existe, da de baja el staging en
  LaunchServices (`lsregister -u`, para no dejar entradas fantasma), borra lo sobrante y
  relanza con `open`. La app termina por la via normal (`applicationShouldTerminate` →
  `shutdown()`). Si la carpeta del bundle no es escribible, el error pide instalar a mano.
- **Requisito de firma**: el requisito designado es `identifier "es.kagami.mac" and
  certificate leaf = H"…"`, asi que **los releases tienen que compilarse con el mismo
  certificado local** (`scripts/setup-signing.sh` / `build-app.sh`). Eso es lo que
  rechaza un DMG manipulado o firmado por otro (incluido ad-hoc) y lo que conserva los
  permisos TCC tras actualizar. Una app firmada ad-hoc no puede actualizarse a si misma
  (su requisito es un cdhash): se rechaza y se muestra el error.
- **Probar sin publicar nada** (`build-app.sh` a un directorio de pruebas con
  `KAGAMI_OUT_DIR`, bajando `CFBundleShortVersionString` y re-firmando con el mismo
  certificado): `KagamiMac --self-update` instala sin preguntar lo que diga la API real;
  `KagamiMac --self-update-dmg <ruta.dmg> <version> [sha256]` usa un DMG local.

## Arquitectura

```
Package.swift
Sources/
  KagamiCore/        sin WebRTC ni UI; todo lo testeable
    Protocol.swift           modelos Codable, espejo de packages/shared/src/schemas.ts (UN fichero)
    SignalingClient.swift    URLSessionWebSocketTask: ping, backoff, AsyncStream de eventos
    SessionStateMachine.swift  reductor puro: idle → connecting → negotiating → sharing/paused → ended/failed
    QualitySettings.swift    modo, resolucion, bitrate, codec, fuente de audio, aspecto (equivalentes de quality/resolution/codec.ts)
    AspectGeometry.swift     sourceRect/destinationRect de cada modo de aspecto (puro)
    PCMConverter.swift       PCM de cualquier disposicion -> Int16 estereo 48 kHz (con remuestreo)
    SDPTools.swift           Opus estereo 128 kbps (port de audioQuality.ts)
    ServerEndpoint.swift     direccion del server → wss://…/ws
  KagamiAudioBridge/ Objective-C: dispositivo de audio de libwebrtc (KGMSystemAudioDevice) + buffer de
                     jitter (KGMJitterRing) + receptor de pruebas (KGMRecordingAudioDevice)
  KagamiMedia/       ScreenCaptureKit + WebRTC + orquestacion
    SenderSession.swift      @Observable: une señalizacion, captura y WebRTC; es lo que lee la UI
    MediaEngine.swift        fabrica libwebrtc, MirrorPeer (codecs, parametros, ICE, stats)
    ScreenCapture.swift      SCStream de tamaño fijo, aspecto en el origen, updateContentFilter, selector del sistema
    AudioInput.swift         dispositivos de entrada de CoreAudio y su captura (AUHAL)
    SystemAudioTap.swift     process tap de Core Audio que captura y silencia el audio local
    MediaSink.swift          destino estable de frames y audio; se reapunta al motor nuevo al renegociar
    EncoderFactory.swift     nivel H.264 (ver abajo)
  KagamiUI/          menu de barra (AppKit), ventanas SwiftUI y delegado; testeable
  KagamiMac/         ejecutable minimo que arranca KagamiUI
  kagami-smoke/      cliente de humo de señalizacion (solo verificacion)
  kagami-selftest/   pruebas en proceso de la tuberia de medios, audio, tap silenciador (`--tap-test`) y cursor (`--cursor-test`) (solo verificacion)
Packages/KagamiVirtualDisplay/   pantalla virtual (otro paquete; esta app solo consume su contrato)
```

Decisiones que reproducen las reglas del emisor web:

- **Solo H.264 o VP8**, nunca VP9/AV1: `setCodecPreferences` con H.264+VP8 (+rtx/red/fec).
  Por defecto H.264 primero (por hardware) y VP8 de respaldo. Dentro de H.264, los
  perfiles baseline van primero. Ojo: `docs/webrtc-codec.md` documenta que **en la LG
  H.264 anula los modos de aspecto** (plano de video por hardware); si importa,
  elegir VP8 en Quality ▸ Codec. Los stats del menu muestran el codec **realmente**
  negociado y el encoder (`VideoToolbox` o `libvpx`).
- **Resolucion fija por conexion**: el lienzo (720p/1080p/nativa con tope 1440p, siempre
  **16:9**, que es lo que es la tele) se calcula al crear la `PeerConnection`.
  `degradationPreference = maintain-resolution`, `scaleResolutionDownBy = 1`,
  `RTCVideoSource.adaptOutputFormat` al tamaño del lienzo. Cambiar de fuente solo hace
  `SCStream.updateContentFilter`; con `scalesToFit` + fondo negro, una fuente de otra
  proporcion (p. ej. un portatil 16:10) se mete con bandas dentro del mismo lienzo. **Nunca
  se cambia el tamaño de un stream en curso** (congela el decodificador de la LG,
  `docs/webrtc-quality.md`); ver "Cambiar resolucion o codec en vivo".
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

### Cambiar resolucion o codec en vivo

Resolucion y codec se pueden cambiar con la sesion compartiendo (Quality ▸ Resolution /
Codec). No se toca el stream existente: se hace lo mismo que el web al reconstruir la
conexion tras un atasco del decodificador.

1. La fase pasa a `applying` (la linea de estado dice «Applying new settings…») y se cierra la
   `RTCPeerConnection` actual.
2. Se crea un `MediaEngine` NUEVO (fabrica, pistas, encoder con el nivel H.264 del tamaño nuevo)
   y se reapunta el `MediaSink`; el `SCStream` se reutiliza y solo recibe
   `updateConfiguration` con el lienzo nuevo.
3. Se manda una oferta de una `RTCPeerConnection` NUEVA por la misma señalizacion. libwebrtc
   da a cada conexion un id de sesion distinto en la linea `o=`; la tele (`handleOffer` en
   `ScreenView.tsx`) compara ese id (`sdpSessionId`) con el de la conexion que tiene y, al ser
   distinto, monta una conexion y un decodificador nuevos en vez de aplicarla como re-oferta.
4. Fase `negotiating` hasta que ICE conecta; despues, `sharing`. Si se pulsa Stop o la tele
   se va a mitad, manda la maquina de estados de siempre.

Los items de resolucion y codec solo estan activos en reposo o compartiendo (no conectando,
pausado, reconectando ni aplicando). El bitrate, el modo, el aspecto y el audio siguen siendo
en vivo y no renegocian nada.

### Modos de aspecto (Auto, Expanded, 16:9, 4:3, 21:9)

La web los aplica con CSS en la tele (`aspect.ts`, mensaje `set-aspect-mode`), y
`docs/screen-aspect.md` documenta que **en la LG con H.264 por hardware ese CSS no
funciona** (plano de video del decodificador), que es justo el codec por defecto de esta app.
Como la app nativa es dueña del lienzo, el reencuadre se hace **en el origen**, dentro del
lienzo de tamaño fijo, con `SCStreamConfiguration.sourceRect` (que parte de la fuente se
captura) y `destinationRect` (donde se pinta en el lienzo), sin tocar la resolucion de salida
y con cualquier codec. La geometria vive en `KagamiCore/AspectGeometry.swift` (pura, con
tests) y reproduce la semantica de `aspect.ts` para una tele 16:9:

| Modo | `sourceRect` | `destinationRect` | Resultado |
|---|---|---|---|
| Auto | fuente entera | caja de la proporcion de la fuente (contain) | se ve todo, bandas si no es 16:9 |
| Expanded | recorte centrado con la proporcion del lienzo | lienzo entero | llena la tele, recorta bordes (el unico que pierde contenido) |
| 16:9 | fuente entera | lienzo entero | se ve todo, se estira |
| 4:3 / 21:9 | fuente entera | la mayor caja de esa proporcion, centrada | se ve todo, se deforma, bandas |

**No se manda `set-aspect-mode`** durante la sesion para no aplicar el mismo reencuadre dos
veces (una en el origen y otra por CSS). Solo se manda `auto` al empezar, para dejar la tele
limpia si venia de otro emisor. El modo se aplica en vivo con `updateConfiguration`, se
recalcula al cambiar de fuente (el recorte depende de su tamaño) y se guarda en los ajustes.
Con ventana o app elegida en el selector del sistema el recorte usa el tamaño de
`filter.contentRect`; solo esta verificado con una pantalla.

### Fuente de audio

Equivale al selector de `audioSource.ts` (`docs/audio-source.md`):

- **System audio (built-in)**: ScreenCaptureKit, sin instalar nada.
- **Dispositivo de entrada** (BlackHole 2ch, interfaces, microfonos): `AVAudioEngine` con el
  dispositivo elegido por UID (`AudioInput.swift`). Se lista con CoreAudio y la lista se
  refresca sola al conectar o instalar un dispositivo. Como en el web, para audio del sistema
  por esta via hace falta montar BlackHole (dispositivo de salida multiple, ver
  `docs/audio-source.md`). Pide permiso de **microfono** (tambien los dispositivos virtuales).
- **No audio**.

Las dos fuentes entran por el mismo `MediaSink` y el mismo buffer de jitter. SCK captura
siempre (cambiar de fuente no reconfigura el stream) y su audio se descarta si no esta
elegido. La eleccion se guarda en `UserDefaults` por UID (y nombre, para poder mostrar un
dispositivo desconectado); los ajustes de la 0.2.x (`includeSystemAudio`) se migran.

### Desviaciones y hallazgos tecnicos

1. **Audio del sistema dentro de libwebrtc.** El binario de `stasel/WebRTC` implementa
   el protocolo `RTCAudioDevice` (inyeccion de dispositivo de audio) pero **no incluye
   su cabecera**: Swift no puede conformarlo. `KagamiAudioBridge` declara el protocolo
   (copia del de libwebrtc; selectores verificados con `strings` sobre el framework) y
   expone `KGMSystemAudioDevice`, que recibe el PCM de la fuente (Float32 → Int16 estereo
   48 kHz, `PCMConverter`) y lo entrega a libwebrtc en bloques de 10 ms. Es una dependencia
   estructural del layout interno del binario: **al subir de version de WebRTC hay que
   volver a pasar `kagami-selftest --audio-test` y `--device-test`**. Version fijada:
   `158.0.0` (exacta).

   **Causa del audio robotico de la 0.2.1.** El ADM de libwebrtc (`objc_audio_device`) copia
   `frameCount` *elementos Int16* del `AudioBufferList`, no tramas. Con estereo intercalado
   hay que pasar tramas × canales (960 para 10 ms); la 0.2.1 pasaba 480 y al codificador solo
   llegaba la **primera mitad de cada chunk de 10 ms** (`media-source.totalSamplesDuration` =
   50 % del audio entregado): 5 ms de audio y 5 ms de hueco que el receptor tapaba con
   concealment. Se encontro midiendo en el receptor, no leyendo el codigo. Otros dos
   problemas medidos, mas pequeños: libwebrtc aplicaba AEC/AGC/supresion de ruido/filtro paso
   alto a audio de sistema (nivel −11 dB, la supresion trata la musica como ruido; el web los
   desactiva con constraints, ahora tambien aqui) y el buffer vaciaba a ceros ante rafagas,
   deriva o bloqueos de SCK. Lo que **no** era: la conversion de formato (SCK da 48 kHz,
   2 canales, Float32 no intercalado, bloques de 960 tramas cada ~21,3 ms con rafagas
   puntuales; el conversor lo lee del `AudioStreamBasicDescription` real) ni la cadencia del
   bombeo (hueco maximo medido ≈ 15 ms con un timer de 10 ms).

   **Buffer de jitter** (`KGMJitterRing`): no sirve audio hasta acumular 60 ms (histeresis de
   arranque; tras un vaciado vuelve a esperar ese nivel en vez de meter huecos sueltos de
   10 ms), absorbe la deriva entre el reloj de la fuente y el del sistema consumiendo a
   1 ± 0,5 % con interpolacion lineal segun el nivel filtrado, rampas de 4 ms en los bordes de
   un corte, y solo recorta de golpe si se acumulan 240 ms. El bombeo entrega los chunks que
   el reloj monotono dice que tocan (libdispatch junta los disparos perdidos de un timer).
   Contadores `underruns`/`trims` en el dispositivo y en `StreamStats` (la linea de stats del
   menu añade «audio cuts N/M» si no son cero).

   **Medicion** (seno de 440 Hz entregado con el calendario de llegadas de SCK grabado de
   verdad, 14 s, receptor = web de la tele en Chromium con el audio grabado por WebAudio;
   «nivel» se compara con −15,3 dBFS enviados; «discontinuidades» = saltos de la onda):

   | Configuracion | Nivel | Discontinuidades |
   |---|---|---|
   | 0.2.1 (frameCount mal + procesado de voz + buffer antiguo) | −26,1 dBFS | 1636 |
   | solo `frameCount` corregido | −23,7 dBFS | 0 |
   | solo procesado de voz desactivado | −15,5 dBFS | 2763 |
   | todo corregido | −15,3 dBFS (dispersion 0,2 dB) | 0 |

   Con el receptor de libwebrtc en proceso salen las mismas conclusiones. El buffer nuevo no
   cambia la tabla anterior (el algoritmo viejo no fallaba con ese calendario); su efecto se ve
   en `kagami-selftest --device-test` (lo que el dispositivo entrega a libwebrtc, 30 s):
   deriva de la fuente ±0,19 %: 0.2.1 → 5–10 saltos y 5 huecos de silencio, nuevo → 0 y 0;
   bloqueos de 60 ms cada 2 s: 0.2.1 → 38 saltos, 16 huecos y 8 recortes bruscos
   (24 256 tramas tiradas), nuevo → 0 saltos y 4 cortes limpios (con rampa; uno por cada
   bloqueo que supera el colchon de 60 ms más el jitter).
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
| `swift test` | 88 tests: JSON de cada mensaje contra `schemas.ts`, alfabeto/longitud/normalizacion del codigo, todas las transiciones de la maquina de estados (incluida la reanudacion y la renegociacion `applying`), mensajes de SPECS §6.1, backoff, URLs del server, ajustes y su migracion, SDP de Opus estereo, `PCMConverter` (plano/intercalado, mono, Int16, remuestreo), geometria de los modos de aspecto, buffer de jitter con llegadas a rafagas/deriva/bloqueos (simulacion determinista, contra el algoritmo de la 0.2.1) y el menu (submenus de audio y aspecto, items en su sitio) |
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

| `kagami-selftest --audio-test` (receptor libwebrtc en proceso) y `scripts/smoke-e2e-web.sh` con `TV_AUDIO_OUT` (receptor real: la web de la tele en Chromium, audio grabado con WebAudio) | seno de 440 Hz con las llegadas de SCK grabadas de verdad: 0.2.1 → nivel −26 dBFS y ~1650 discontinuidades en 13,6 s; ahora → −15,3 dBFS (lo enviado) y 0 discontinuidades. Detalle abajo |
| `kagami-selftest --device-test` | lo que el dispositivo entrega a libwebrtc con perfiles de llegada de SCK: 0 saltos de forma de onda y 0 huecos con rafagas, deriva ±0,19 % y 30 s; 0.2.1 → hasta 38 saltos y 16 huecos |
| `kagami-selftest --sck-audio-trace` | audio REAL de ScreenCaptureKit: formato, tamaños, cadencia y deriva (usado para grabar el calendario de llegadas que se reproduce en los otros tests) |
| `scripts/smoke-e2e-web.sh h264 --switch-resolution-at 8 720p` (y `native`, y `--switch-codec-at 7 vp8`; tambien con `--real-capture`) | la tele monta una `RTCPeerConnection` nueva (`TV_PEERS count=2`, otro id `o=` en cada oferta) y el `<video>` pasa de 1920×1080 a 1280×720 (o 2560×1440) y sigue avanzando |
| `scripts/smoke-e2e-web.sh h264 --real-capture --aspect-sweep …` | captura de la pagina de la tele en Chromium con cada modo de aspecto, sobre captura real: auto (bandas), expanded (recorta y llena), 16:9 (estira y llena), 21:9 y 4:3 (caja centrada con bandas, fuente entera) |

| Actualizacion automatica (build de pruebas con version 0.2.0 en un directorio temporal, API real de GitHub) | detecta 0.2.3, descarga, verifica SHA-256 y requisito designado, copia junto al bundle, relevo y relanzamiento: la app relanzada es 0.2.3 con la firma valida; sin DMG montados ni entradas nuevas de `kagami.app` en LaunchServices. Rechazados (la app sigue en 0.2.0, sin staging ni DMG montado): DMG firmado ad-hoc, ejecutable manipulado tras firmar, version distinta de la esperada, SHA-256 que no coincide y carpeta no escribible |

**No verificado — pendiente de la tele fisica (LG)**: que decodifique este H.264
(nivel 4.2, baseline) o VP8 de este emisor, la fluidez y la latencia reales, que la
tele acepte la re-oferta tras un ICE restart, y el comportamiento de los modos de
aspecto con H.264 (ver `docs/webrtc-codec.md`).

**Observacion sin resolver (no es de esta app)**: la respuesta SDP de la web de la tele para
Opus es `minptime=10;useinbandfec=1`, sin `stereo=1`; la oferta del emisor si lo lleva
(`SDPTools`), igual que el emisor web. No se ha comprobado si el encoder acaba en estereo o
mono con esa respuesta (los tests de audio miden el canal izquierdo).

**Sin verificar en absoluto** (no automatizable aqui): la UI de la barra de menus en
pantalla (se compila y arranca, pero nadie la ha mirado), el selector del sistema
(`SCContentSharingPicker`), el reencuadre de aspecto con una ventana o app elegida (solo probado con pantalla), la captura de un dispositivo de entrada real como BlackHole (se lista y compila, pero requiere el permiso de microfono y no se ejercito), el cambio de fuente en vivo con varias pantallas, `peer-disconnected` en la linea de estado (solo probada la maquina de estados), la UI de la pantalla virtual (el interruptor del menu; el paquete y su captura si estan probados), el Quit con `leave` (compila, no se ha ejercitado la salida real), abrir al iniciar
sesion (`SMAppService` solo funciona bien con el `.app` instalado) y el rendimiento
de captura a resolucion nativa.
