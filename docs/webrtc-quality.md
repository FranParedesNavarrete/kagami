# Resolucion fija desde el primer frame, bitrate real, y recuperacion

> Segunda y tercera causa detras del fallo de la puerta de M0 — Safari
> congelandose al subir de calidad (resolucion cambiando a mitad de
> stream) y, ya sin ese problema, el video emborronandose en movimiento
> (techo de bitrate por defecto de Chrome). La causa principal — codec
> sin forzar — esta en `docs/webrtc-codec.md`. Este documento cubre el
> mecanismo de calidad y la recuperacion automatica, en dos rondas: la
> primera fijo resolucion baja y penso que el problema era el caudal; la
> segunda, con datos reales de una corrida de 4.5 min, corrigio eso.

## Ronda 1 — el sintoma original (antes de saber lo del codec)

Con Safari (que si negocia H.264): los primeros ~30 s el espejo se veia
a baja resolucion — arranque conservador tipico de WebRTC — y en el
momento exacto en que subia a la resolucion real (pantalla Retina del
Mac) la tele se congelaba y no volvia. No era degradacion progresiva:
era el salto de calidad el que la mataba.

Dos hipotesis a distinguir:
- (a) el caudal a resolucion completa supera lo que decodifica la tele.
- (b) el CAMBIO de resolucion en mitad del stream mata al decodificador
      **por hardware** de webOS — un patron conocido en teles; incluso
      una resolucion baja fallaria si llega despues de un cambio.

Con el hallazgo del codec (`docs/webrtc-codec.md`) ya sabemos que (b) es
la explicacion real para Safari: su decodificador de hardware H.264 no
digiere la renegociacion de resolucion a mitad de stream. Pero el
mecanismo que se construyo para distinguirlas sigue siendo la forma
correcta de evitarlo, independientemente del diagnostico.

## Que se hizo (ronda 1): resolucion y bitrate fijos, bajos

`apps/web/src/lib/quality.ts` definio tres escalones por
**resolucion** (720p/1.5Mbps, 1080p/2.5Mbps, 1080p/5Mbps):

- `getDisplayMedia` pedia el ancho/alto/fps del escalón elegido **con
  numeros llanos**, no `exact`. Nota tecnica que sigue siendo valida:
  Chromium **rechaza `exact` en `getDisplayMedia` con un `TypeError`
  sincrono** — no es un `OverconstrainedError` recuperable, directamente
  no arranca la captura. Con numeros llanos (o `ideal`, da igual) Chrome
  SI recorta y escala de verdad al valor pedido (`resizeMode:
  "crop-and-scale"` en `track.getSettings()`).
- `applyQualityToSender()` fijaba `scaleResolutionDownBy: 1`,
  `maxBitrate` explicito y `degradationPreference: "maintain-resolution"`
  en el `RTCRtpSender`, aplicado **antes** de crear la oferta.

Esto arreglo el congelamiento de Safari (resolucion constante de
principio a fin), pero el techo de bitrate elegido (1.5–5 Mbps) era
conservador — una suposicion, no una medida.

## Que corrigio la ronda 2: medicion real de una corrida que SI funciono

Chrome, pantalla completa, 4.5 min, sin cortes. Estadisticas de
`getStats()` al final:

| Campo | Valor |
|---|---|
| Codec | VP8, 3024x1964 (nativa, Retina) |
| fps enviados / fuente | 16 / 27 |
| targetBitrate / enviado real | 2.33 Mbps / 1.9 Mbps |
| availableOutgoingBitrate | 5.65 Mbps — **mas del doble sin usar** |
| qualityLimitationReason | `none` (bandwidth 0, cpu 0) |
| qualityLimitationResolutionChanges | 0 |
| qpSum/framesEncoded | 106 — compresion altisima |
| packetsLost / RTT / jitter | 0 / 4 ms / 25 ms |
| totalEncodeTime por frame | 9.6 ms — al encoder le sobra margen |

Diagnostico: **Chrome topa el bitrate de screenshare en ~2.5 Mbps por
defecto**, y eso no es limite de red (`availableOutgoingBitrate` iba
sobrado) ni de CPU (`totalEncodeTime` con margen, `qualityLimitationReason:
none`). El QP medio altisimo con ese techo es lo que emborronaba el
video en movimiento. Y `qualityLimitationResolutionChanges: 0` confirma
que fijar la resolucion (ronda 1) funciono — el problema que quedaba
era puramente de bitrate. El fps bajo (16 de 27) tambien se explica:
`degradationPreference: "maintain-resolution"` sacrifica **framerate**
en vez de resolucion cuando el bitrate objetivo no alcanza — exactamente
lo que se le pidio, solo que el objetivo era demasiado bajo.

### Cambios aplicados

- `apps/web/src/lib/quality.ts`: los escalones pasan a ser de
  **bitrate puro** — 2.5 / 5 / 8 / 12 Mbps, arrancando en **8 Mbps**
  (hay margen de sobra medido, no hace falta partir conservador).
- `getDisplayMedia` deja de pedir ancho/alto: la resolucion nativa
  (Retina incluida) fue la que se probo en la corrida que funciono. Solo
  se pide `frameRate: 30` como numero llano.
- `scaleResolutionDownBy: 1` y `degradationPreference:
  "maintain-resolution"` se mantienen — con bitrate de sobra, ese modo
  ya no cuesta framerate como pasaba a 2.5 Mbps.

### Selector de calidad en la UI del emisor

Cuatro botones en `SenderView` (2.5/5/8/12 Mbps), sin recompilar ni
redesplegar, recordado en `localStorage`. Sirve para encontrar el techo
real de bitrate de una tele por prueba y error desde el sofa —
subiendo esta vez, no bajando.

### Diagnostico SIEMPRE visible (no solo `?debug=1`)

Este bug se diagnostico a ciegas la primera vez (hubo que pedirle a
Fran que midiera `getStats()` a mano). Para que no vuelva a pasar, la
UI del emisor muestra permanentemente mientras comparte: codec,
resolucion, fps, bitrate real (delta de bytes/tiempo), **QP medio**
(delta de `qpSum`/`framesEncoded`) y `qualityLimitationReason` — los
campos exactos que hicieron falta para diagnosticar esto. `?debug=1` +
`DebugOverlay` siguen existiendo, pero solo para el lado de la tele
(`framesDecoded`/`framesDropped`/`bytesReceived`/resolucion recibida y
estado de ICE/conexion — relevante para el mecanismo de recuperacion de
abajo, no para diagnostico rutinario de calidad).

## Recuperacion automatica (nunca una imagen congelada para siempre)

> **Actualizado en la ronda 5 (ver abajo):** esta seccion describe la
> red de seguridad para un **decodificador atascado**. Los problemas de
> **red** (`connectionState` `disconnected`/`failed`) ya NO pasan por la
> reconstruccion completa que se describe aqui: tienen su propio camino,
> un ICE restart real sobre el mismo peer connection. Y el criterio de
> "atasco" ya no es solo `framesDecoded` quieto (ver 5.4).

`ScreenView` vigila `framesDecoded` cada segundo mientras comparte
(`STALL_RESTART_MS = 5000`, `STALL_GIVEUP_MS = 15000`, ambos en
`ScreenView.tsx`):

1. Si `connectionState === "connected"` pero `framesDecoded` no avanza
   durante 5 s → manda `{type: "restart-ice"}` al emisor por el canal
   de señalizacion existente (nuevo mensaje en
   `packages/shared/src/schemas.ts`, relayado por
   `apps/server/src/ws/signaling.ts` igual que offer/answer/ice).
2. El emisor, al recibirlo, cierra su `RTCPeerConnection` actual y crea
   una nueva **reutilizando el mismo `MediaStream`** ya capturado (no
   vuelve a pedir `getDisplayMedia`, no hay picker de nuevo) — ver
   `startPeerConnection()` en `SenderView.tsx`.
3. Si a los 15 s totales sigue sin avanzar, la tele se rinde: cierra la
   sesion, avisa al emisor (`leave`, que el emisor ve como
   `peer-left`) y pide una sala nueva — nunca deja la imagen congelada
   sin mas.

**Limitacion conocida, sin verificar todavia**: un `restart-ice`
renegocia la conexion, pero si lo que se cuelga es el **decodificador
de la propia tele** con la conexion viva (no la red ni el
`RTCPeerConnection`), reiniciar el ICE puede no arreglar nada — ahi el
problema no es de conectividad. Este mecanismo no se ha probado contra
un atasco real de decodificador (los tres tests que lo motivaron son
anteriores a su implementacion). Lo que si esta garantizado pase lo que
pase: a los 15 s totales sin avance, `STALL_GIVEUP_MS` saca de la imagen
congelada y vuelve a un codigo nuevo, aunque el restart-ice no haya
servido de nada. Verificado que el protocolo funciona (tests de
`packages/shared` y `apps/server`) y que la mecanica de WebRTC es
correcta; la prueba de fuego de si el restart-ice en si rescata algo es
la proxima corrida de 10 minutos real en la tele.

## Ronda 3 — la causa raiz real no era el bitrate, era la RESOLUCION

Medido a 2.5 Mbps, Chrome + VP8, pantalla completa:

| Campo | Valor |
|---|---|
| fps enviados / fuente | 11 / 27 |
| QP | 106 |
| Resolucion | 3024x1964 (nativa Retina) |
| Encoder | `libvpx` — **software**, no hardware |
| totalPacketSendDelay/packetsSent | 19 ms |
| Lo mismo a 12 Mbps/nativa | 83 ms |
| availableOutgoingBitrate | 5.8 Mbps (sobra ancho de banda) |

**No era el bitrate: era la resolucion.** Codificar 5.9 Mpx por frame en
software no da tiempo, sea cual sea el bitrate permitido — subir el
techo de bitrate (ronda 2) no arregla un encoder que va con retraso por
pura carga de pixeles; de hecho lo empeora (83 ms de retraso a 12 Mbps
frente a 19 ms a 2.5 Mbps, MAS bitrate MAS trabajo por frame). Ese
retraso de codificacion+envio es lo que desincroniza el audio, que sale
del sistema operativo sin pasar por ningun encoder y va instantaneo.

Confirmacion cruzada: Safari, que captura la pantalla a **media
resolucion** (puntos logicos de macOS, no pixeles Retina — ver la
matriz abajo), dio **30 fps y 0.1–0.2 s de delay**, el mejor resultado
de todas las pruebas de esta sesion. No era merito de Safari en si —
era que, sin querer, capturaba menos pixeles.

### Cambios aplicados

- **Resolucion fija, calculada, no en pixeles absolutos**
  (`apps/web/src/lib/resolution.ts`): tres escalones — 720p, 1080p
  (por defecto) y nativa. `scaleResolutionDownBy` se calcula como
  `capturedWidth / targetWidth` (minimo 1, nunca se "subescala")
  **a partir de la resolucion real que devolvio `getDisplayMedia`**, no
  un numero fijo — un Mac con Retina (3024px) y uno sin Retina (1512px)
  necesitan factores de escala distintos para llegar al mismo 1080p. Se
  fija antes de la oferta y no cambia nunca a mitad de stream (sigue
  prohibido, ver arriba).
- **Bitrate por defecto bajado a 5 Mbps** (`apps/web/src/lib/quality.ts`):
  a 1080p sobra de sobra y no satura; los 8/12 Mbps de la ronda 2 solo
  tenian sentido cuando se pensaba que el bitrate era la causa raiz.
- **Limite adaptativo de bitrate**: el efectivo nunca debe superar
  `availableOutgoingBitrate`. Cada segundo (mismo intervalo que las
  estadisticas) se lee ese valor via `getAvailableOutgoingBitrate()` y
  se recorta `maxBitrate` a `min(preset, 85% de disponible)` con
  `capMaxBitrate()` — los presets de la UI son un **techo** deseado, no
  un valor fijo. Aviso en la UI si el bitrate enviado supera al
  disponible, o si el retraso de codificacion+envio pasa de ~20 ms.
- **fps de origen junto a los enviados** en la linea de estadisticas del
  emisor (`27→11`): hace evidente al instante que el encoder no llega,
  sin tener que pedir un volcado de `getStats()` a mano otra vez.
- **`contentHint`** configurable en la pista de video (`'motion'` para
  video en movimiento, `'detail'` para trabajo de escritorio, por
  defecto `'detail'`): pista para el encoder de que priorizar.

### Matriz de navegadores medida (2026-08-29)

| Emisor | Codec | Resultado |
|---|---|---|
| Chrome | VP8 | El que funciona: hasta 4.5 min reales sin cortes (ronda 2). A 2.5 Mbps/nativa, 11 fps y QP 106 por el coste de resolucion (ronda 3). |
| Chrome | H.264 | **Roto en origen**: ~3 fps, 0.0 Mbps — el codificador H.264 de Chrome en Apple Silicon no llega a producir nada utilizable. Si se elige igualmente, la UI avisa y recomienda VP8 (no bloquea). |
| Brave | VP8 o H.264 | **0.0 Mbps con los dos** — no llega a codificar nada, con ningun codec. La UI detecta Brave (`navigator.brave.isBrave()`) y avisa de que puede hacer falta desactivar los Shields para este sitio. |
| Safari | H.264 (unico que ofrece) | Capturaba a **media resolucion** (puntos logicos de macOS, no pixeles Retina) — sin querer, esto le daba el mejor resultado de fps/delay de toda la matriz (ver arriba). Se intenta pedir resolucion nativa via constraints `width`/`height` en `ideal` calculados con `devicePixelRatio`, sin garantia de que Safari lo honre — pendiente de confirmar en real. La UI avisa de la limitacion de resolucion y de que no captura audio de sistema (ver `docs/audio-source.md`). |

Ninguno de los tres avisos (Chrome+H.264, Brave, Safari) bloquea nada —
solo informan, porque son datos medidos sobre ESTA combinacion de
hardware (Apple Silicon) y no necesariamente universales.

## Ronda 4 — la conclusion de la ronda 3 estaba equivocada: no era la resolucion, era el tope que le habiamos puesto

Fran cerro la puerta de M0 (2026-08-29) con una corrida real: Chrome→LG,
VP8/libvpx, **resolucion nativa 3024×1964**, ~17.7 min de captura y
>15 min de conexion continua.

| Campo | Ronda 3 (2.5 Mbps, nativa) | Ronda 4 (sin tope bajo, nativa) |
|---|---|---|
| fps enviados / fuente | 11 / 27 | **26 / 26** |
| `qualityLimitationReason` | (implicito: bandwidth) | **`none`, los 1059 s completos** |
| `qualityLimitationResolutionChanges` | — | **0** |
| QP medio | 106 | **31** |
| Paquetes perdidos (video+audio) | — | **0** |
| PLI / NACK / FIR | — | **0 / 0 / 0** |
| RTT | — | **4 ms** |
| Retraso de codificacion | 19 ms (a 2.5 Mbps) / 83 ms (a 12 Mbps) | **11.7 ms** |
| Retraso de cola de envio | — | **1.25 ms** (al final de la corrida) |
| `availableOutgoingBitrate` | 5.8 Mbps | **53.5 Mbps** |
| Bitrate usado | 1.9–2.33 Mbps | **6.4 Mbps** |
| Latencia extremo a extremo | — | **210 ms** (metodo reloj, muestra unica — ver nota abajo) |

**La conclusion de la ronda 3 ("no era el bitrate, era la resolucion")
estaba mal — o mas precisamente, incompleta.** La resolucion nativa
Retina (5.9 Mpx/frame) **no es** un cuello de botella para libvpx en
este hardware: codificada sin restricciones, da 26 fps de 26 con QP 31
y sin ninguna limitacion reportada. Lo que de verdad pasaba en la ronda
3 era mas simple y mas evitable: **con el tope de bitrate en 2.5 Mbps,
libvpx tenia que comprimir 5.9 Mpx en muy poco caudal**, y ahi si
disparaba el QP a 106 y sacrificaba fps para poder mantener la
resolucion (`degradationPreference: "maintain-resolution"` hacia
exactamente lo que se le pedia — sacrificar framerate, no resolucion —
solo que el objetivo de bitrate era demasiado bajo para el trabajo que
tenia delante).

Hay ademas un efecto secundario que confundio el diagnostico en su
momento: **`availableOutgoingBitrate` solo estima hasta lo que
realmente se esta enviando** — no es una medida independiente de la
capacidad real de la red, es una estimacion basada en el trafico
observado. Con el bitrate topado en 2.5 Mbps, esa metrica marcaba
~5.8 Mbps disponibles; sin topar nada, la misma red (el mismo cable,
el mismo router) marca **53.5 Mbps**. No es que la red mejorara: es que
nunca se le habia dado la oportunidad de demostrar cuanto podia llevar
de verdad. Cualquier lectura de `availableOutgoingBitrate` hecha con un
`maxBitrate` bajo activo subestima la red por diseño de la propia
metrica — hay que tenerlo en cuenta la proxima vez que se diagnostique
algo por esta via.

No era la CPU (el encoder tenia margen de sobra, ronda 3 ya lo media
con `totalEncodeTime`). No era la red (53.5 Mbps disponibles, 4 ms de
RTT, cero paquetes perdidos). Era, literalmente, el numero que el
propio proyecto le habia puesto de techo — dos rondas seguidas
diagnosticando sintomas de una causa que no se cuestiono hasta tener
una corrida sin ese techo con la que comparar.

### ¿Sigue teniendo sentido 1080p por defecto?

**Propuesta, no decision** — la resolucion por defecto es una eleccion
de producto, no algo que el agente deba fijar por su cuenta:

Con esta medicion, la resolucion nativa ya no tiene ninguna desventaja
de calidad medida en esta LG concreta (26/26 fps, QP 31, sin
limitacion) contra un bitrate de 6.4 Mbps de los 53.5 disponibles —
sobra margen para subir el preset de calidad tambien si hiciera falta.
Argumentos a favor de subir el default a "nativa":
- Es la configuracion que efectivamente se midio en la corrida que
  cierra la puerta — cualquier otra cosa (1080p) es, de nuevo, una
  eleccion sin medir tras esta sesion.
- Mas nitidez real en la tele sin coste medido en esta maquina.

Argumentos para dejarlo en 1080p:
- La corrida se hizo en un Mac con GPU/CPU concretos; otro Mac mas
  modesto (o una ventana/pestaña en vez de pantalla completa a mayor
  resolucion aun) podria no tener el mismo margen de encoder.
  `qualityLimitationReason: none` en ESTA maquina no es una garantia
  universal.
- 1080p sigue siendo mas que suficiente para presentar/ver contenido
  (el caso de uso principal de kagami) y deja mas margen de red y CPU
  como colchon para condiciones peores (otra LAN, otro Mac, streaming
  simultaneo de audio).

Sin una segunda medicion en otro hardware, la recomendacion de este
documento es **mantener 1080p por defecto** y dejar "nativa"
seleccionable (como ya lo es) para quien quiera el maximo detalle a
sabiendas — pero es una recomendacion, la decision es de Fran.

## Ronda 5 — cortes de señal viendo peliculas: reconexion, ICE restart, sin ratchet de bitrate (SIN MEDIR EN LA TELE)

> **Estado: implementado y probado en local (tests unitarios, de
> integracion del WebSocket y e2e en Chromium contra el server real);
> pendiente de medir en la tele.** Nada de lo que sigue esta verificado
> contra la LG ni con Wi-Fi real: la lista de lo que hay que comprobar
> alli esta al final de la ronda. Motivo: el usuario reporto conexion
> lenta a veces y perdida de señal ocasional viendo peliculas (Mac → LG
> por Wi-Fi), y la revision de codigo encontro estas causas concretas.

### 5.1 La señalizacion no se reconectaba y un parpadeo mataba la sala

`useSignaling` ponia "closed" y no volvia a intentarlo; el server, al
cerrarse el socket, llamaba a `rooms.leave` y borraba la sala, asi que la
tele daba la sesion por terminada **aunque el video P2P siguiera
perfectamente vivo** (la señalizacion solo hace falta para negociar).

Cambio (protocolo y mensajes exactos en `SPECS.md` §6.1, aditivo y
retrocompatible):

- Cliente (`apps/web/src/hooks/useSignaling.ts`): reconexion con backoff
  exponencial (0.5 s → 5 s, con jitter), inmediata al volver `online` o la
  pestaña a primer plano; al reconectar manda `resume-room` con el token
  de la sala. Latido de aplicacion (`ping` cada 10 s, reconecta tras 25 s
  sin recibir nada) porque los ping de protocolo no son visibles desde JS.
- Server (`roomService.ts`, `ws/signaling.ts`): ventana de gracia de 60 s
  (`PEER_GRACE_TTL_MS`) tras un corte **sin cierre limpio**, tambien para
  el espejo y para la pantalla (que creo la sala); un cierre limpio
  (cerrar la pestaña, `leave`) sigue matando la sala al instante. Token de
  reanudacion por lado, hueco del emisor reservado durante la ventana, y
  pasada la ventana el codigo no sirve a nadie.
- `ws/heartbeat.ts`: ping de protocolo cada 20 s, termina al socket que no
  contesto al anterior.

### 5.2 Nadie reaccionaba a `disconnected`/`failed`

El vigilante de `ScreenView` solo actuaba con `connectionState ===
"connected"`. Y el unico remedio existente (`restart-ice`) hacia que el
emisor **cerrara y reconstruyera el peer connection entero**, lo que
reinicia la cadena de decodificacion de la tele: matar moscas a
canonazos para un problema de red.

Ahora (`lib/iceRecovery.ts`, `SenderView.tsx`, `ScreenView.tsx`):

1. El emisor (que es quien ofrece) escucha `connectionstatechange`:
   `failed` → ICE restart inmediato; `disconnected` mas de 3 s → ICE
   restart. Es un `createOffer({iceRestart: true})` sobre el **mismo**
   peer connection: mismas pistas, mismo DTLS, mismo `<video>`.
2. La pantalla acepta esa re-oferta sobre su peer connection existente en
   vez de montar uno nuevo. Distingue "re-oferta del mismo emisor" de
   "el emisor reconstruyo todo" por el id de sesion de la linea `o=` del
   SDP (`sdpSessionId`): libwebrtc lo mantiene fijo durante la vida de un
   peer connection. Si aplicar la re-oferta falla, cae a una conexion
   nueva con esa misma oferta.
3. Reintento cada 10 s; si tras 3 ICE restarts seguidos la conexion no
   vuelve, **ultimo recurso**: reconstruccion completa del peer
   connection (la de siempre). Cuando la señalizacion vuelve
   (`room-resumed`/`peer-resumed`) y la conexion sigue mal, se repite el
   restart sin esperar (el anterior pudo perderse con el WS caido).
4. La pantalla avisa en pantalla ("reconectando") pasados 3 s sin
   `connected` y solo abandona la sala si pasan 60 s (la misma ventana
   de gracia que el server).

La reconstruccion completa sigue siendo la respuesta al **decodificador
atascado** (la pantalla manda `restart-ice`, sin cambios de protocolo).

### 5.3 El tope adaptativo de bitrate era un posible ratchet a la baja

Cada segundo, `SenderView` recortaba `maxBitrate` a
`min(preset, 85% de availableOutgoingBitrate)`. Pero (ronda 4) esa
estimacion **esta acotada por lo que se esta enviando**: tras un bache
puntual la estimacion baja, el recorte baja el techo al 85% de ella, con
el techo bajo el emisor manda menos, la estimacion no tiene motivo para
subir... y la recuperacion es lenta o no llega. Ademas duplicaba lo que ya
hace el control de congestion de libwebrtc (GCC), que ve perdida y retraso
reales, no una estimacion de segunda mano.

Cambio: **se quito el recorte**. `maxBitrate` es el techo del preset (o
el del modo pelicula) y nada mas; quien adapta por debajo es libwebrtc.
Se conserva la lectura de `availableOutgoingBitrate` para mostrarla en
estadisticas y para el aviso "el bitrate enviado supera al disponible"
(solo informativo). Se elimino `capMaxBitrate` de `lib/quality.ts`.
Alternativa descartada: recortar solo si la estimacion queda muy por
debajo varios segundos y soltar siempre — mas codigo para reproducir peor
lo que GCC ya hace. **Sin medir en la tele**: no se ha comprobado el
efecto en una pelicula real por Wi-Fi; la hipotesis es de revision de
codigo, no de una medicion.

### 5.4 Falso positivo del vigilante de atasco con pantalla quieta

Una captura de pantalla solo produce frames cuando el contenido cambia:
una pelicula en pausa o un escritorio quieto pueden dejar `framesDecoded`
parado sin que falle nada, y el vigilante pedia restart a los 5 s y mataba
la sala a los 15 s. Investigado:

- Sobre si Chrome repite frames de pantalla quieta (zero-hertz screenshare,
  del orden de 1 fps segun contenido y version) **no hay forma de
  afirmarlo desde el codigo de kagami** ni se ha medido aqui: no se
  depende de ello.
- El atasco que se quiere cazar (ronda 1: la tele se congelo al cambiar de
  resolucion) tiene una firma distinta: **llegan bytes de video que no se
  convierten en frames**. Una fuente quieta no manda bytes.

`lib/stallWatch.ts` (`StallDetector`, probado) solo cuenta como atasco
`framesDecoded` quieto **con ≥ 64 KB de video sin decodificar** desde el
ultimo frame, y el cronometro de 5 s/15 s empieza cuando llegan esos bytes,
no desde el ultimo frame (una pelicula 10 minutos en pausa seguida de un
atasco real no se mata de golpe). Coste asumido: un emisor congelado que
deja de enviar del todo con la conexion "connected" ya no se detecta por
aqui (la pantalla no puede arreglarlo reiniciando nada de todos modos).

**No hay e2e de pantalla quieta**: el Chromium de los e2e (flags de media
falsos) siempre emite frames — se midio: 20 fps de `framesDecoded` — y
fingir una captura estatica exigiria tocar el codigo propio, que
`CODESTYLE.md` §4 prohibe. La cobertura es unitaria (`stallWatch.test.ts`).

### 5.5 Modo pelicula

Preset del emisor (selector "Mode" Desktop/Movie encima de "Share screen",
recordado en `localStorage` como el resto, i18n en/es/pt). Todo en
`lib/movieMode.ts`:

| | Escritorio (como siempre) | Pelicula |
|---|---|---|
| `contentHint` | el elegido (`detail` por defecto) | `motion` |
| techo de bitrate | el preset | `max(preset, 8 Mbps)` |
| fps | 30 | 30 como techo duro (`frameRate` max + `encoding.maxFramerate`) |
| buffer de recepcion en la tele | por defecto | `jitterBufferTarget` ≈ 400 ms en receptores de audio **y** video |
| `degradationPreference` | `maintain-resolution` | **`maintain-resolution`** |

`degradationPreference` no cambia en ningun modo: un cambio de
resolucion a mitad de stream congela el decodificador de la LG (rondas 1
y 4); en una pelicula es mejor perder fps que resolucion.

El buffer se pide con un mensaje aditivo, `set-jitter-target` (SPECS.md
§6.1), que se manda **antes** de la oferta; la pantalla lo guarda y lo
aplica cuando tiene receptores (`lib/jitterBuffer.ts`). Se detecta la
funcion (`jitterBufferTarget`, o el antiguo `playoutDelayHint` en
segundos) y, si no existe, no se hace nada: con `?debug=1` la pantalla
muestra el valor recibido y si se aplico. Coste: ≈ 400 ms mas de latencia
(aceptable para ver una pelicula, no para presentar).

Dos riesgos sin medir: `contentHint: "motion"` sobre una captura de
pantalla hace que Chrome trate la pista como video de camara (otro
control de tasa que `detail`) — es el mismo selector que ya existia, pero
su efecto concreto a 8 Mbps en la LG no esta medido; y que el Chromium de
webOS tenga `jitterBufferTarget`.

### 5.6 Codificador visible en las estadisticas

El desplegable de estadisticas del emisor muestra
`outbound-rtp.encoderImplementation` (p. ej. `libvpx`, `VideoToolbox`,
`ExternalEncoder`) y, si el navegador lo informa, `powerEfficientEncoder`.
Sirve para comprobar si H.264 en el Mac sale por hardware o cae a
software — hasta ahora solo se inferia de los fps (la matriz de arriba).
Sin medir: no se ha corrido H.264 en el Mac con esta lectura.

### Que hay que verificar en la tele real (todo pendiente de medir)

1. Que al cortar el Wi-Fi unos segundos (p. ej. 5–20 s) del Mac, o de la
   tele, la sesion **no** termine y el video se recupere solo; cuanto
   tarda en volver la imagen y si hace falta el ICE restart o si basta la
   reanudacion de la señalizacion.
2. Que el navegador de webOS cierre su WebSocket con un codigo **no
   limpio** (1006) ante un corte real; si mandara 1001/1005 el server lo
   trataria como salida deliberada y la sala moriria como antes.
3. Que el ICE restart real, con la tele en `failed`/`disconnected`,
   restablezca la imagen **sin** reiniciar el decodificador (sin parpadeo
   de resolucion ni cuelgue). Es la parte mas incierta: si la LG no digiere
   la re-oferta, la tele cae a la conexion nueva con esa oferta.
4. Que el tope sin recorte (5.3) no empeore ni mejore el comportamiento
   viendo una pelicula por Wi-Fi: medir bitrate enviado,
   `availableOutgoingBitrate`, paquetes perdidos y `qualityLimitationReason`
   en un bache.
5. Que una pelicula en pausa larga ya no dispare restart ni giveup (5.4),
   y que un atasco real de decodificador siga detectandose.
6. Modo pelicula: que `jitterBufferTarget`/`playoutDelayHint` exista en
   el Chromium de la LG (`?debug=1` → "jitter apply"), que el audio siga
   sincronizado con el video, y la latencia real extremo a extremo con 400 ms
   de buffer.
7. Que `contentHint: motion` + 8 Mbps no empeore la imagen ni introduzca
   cambios de resolucion en la LG.
8. `encoderImplementation` de H.264 y de VP8 en el Mac del usuario.

## Relacion con la puerta de M0

**Puerta CUMPLIDA (2026-08-29), medida por Fran** — ver ROADMAP.md para
la tabla completa. Con el codec forzado (`docs/webrtc-codec.md`), la
resolucion fija y calculada, el bitrate adaptativo, y los avisos de
navegador puestos, la corrida de cierre dio 210 ms de latencia extremo
a extremo (objetivo ≤ 400 ms) y 15+ minutos sin un solo PLI.
