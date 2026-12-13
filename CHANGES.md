# Cambios

## 2026-12-13
- **macos**: version 0.2.4
- **macos**: actualizacion desde la propia app: «Check for updates…» / «Update to X.Y.Z…» en el menu y boton en Ajustes; comprueba los releases de GitHub al arrancar y cada 24 h, descarga el DMG, verifica SHA-256 y que el `kagami.app` cumpla el requisito designado de la app en ejecucion (mismo certificado), y lo releva con un script desacoplado que relanza la app; nunca instala sin pulsar
- **macos**: version 0.2.3
- **macos**: ajuste «Mostrar el cursor» (por defecto activado) en Ajustes y en Compartir; sustituye al cursor ligado al modo (que en Película lo ocultaba) y se aplica en vivo con `SCStream.updateConfiguration`, sin reconectar
- **macos**: «Silenciar el audio en este Mac» (con audio del sistema, macOS 14.2+): un process tap de Core Audio con `mutedWhenTapped` captura el audio del sistema y lo silencia en las salidas locales, así solo suena en la tele; sustituye al audio de ScreenCaptureKit mientras está activo (nunca las dos fuentes a la vez), se cambia en vivo y se destruye al pausar, parar, desconectar o salir; si falla o falta el permiso, aviso y vuelta al audio normal. Nuevo `NSAudioCaptureUsageDescription`
- **macos**: `kagami-selftest --tap-test` y `--cursor-test` verifican el tap (nivel entregado, sin tap ni aggregate device tras parar) y el cursor en vivo con ScreenCaptureKit real; `--room` admite `--mute-local` y `--mute-toggle-at`

## 2026-11-30
- **macos**: version 0.2.2
- **macos**: modos de aspecto (Auto, Expanded, 16:9, 4:3, 21:9) en el menu, en vivo y con cualquier codec: el reencuadre se aplica en el origen (`sourceRect`/`destinationRect` de SCK dentro del lienzo fijo, `AspectGeometry`) en vez de por CSS en la tele, que no funciona en la LG con H.264 por hardware; no se manda `set-aspect-mode` para no aplicarlo dos veces
- **macos**: submenu Audio con fuente elegible: audio del sistema (ScreenCaptureKit), cualquier dispositivo de entrada de CoreAudio como BlackHole 2ch (AUHAL, con remuestreo a 48 kHz y permiso de microfono) o sin audio; la eleccion se guarda (y migra el interruptor de la 0.2.x)
- **macos**: resolucion y codec se pueden cambiar compartiendo: renegociacion limpia sobre una `RTCPeerConnection` nueva con el tamaño fijo nuevo (fase `applying`, la tele monta un decodificador nuevo por el otro id de sesion `o=`), reutilizando la señalizacion y la captura
- **macos**: arreglado el audio de sistema robotico: libwebrtc solo recibia la mitad de cada chunk de 10 ms (el ADM copia `frameCount` elementos Int16, no tramas); ademas se desactiva el procesado de voz (AEC/AGC/NS) para audio de sistema y el buffer pasa a ser un jitter buffer con colchon de 60 ms, histeresis, correccion de deriva y contadores (`underruns`/`trims`) en las estadisticas
- **macos**: `kagami-selftest` mide el audio (`--audio-test`, `--device-test`, `--sck-audio-trace`, `--input-devices`), cambia resolucion/codec/aspecto en vivo y `smoke-e2e-web.sh` graba el audio y las capturas de la tele (Chromium)
- **macos**: `build-app.sh` da de baja en LaunchServices sus copias temporales y la de `build/`, que llenaban el lanzador de apps de «kagami» duplicados
- **macos**: firma estable con un certificado local (`scripts/setup-signing.sh`) para que el permiso de Grabacion de pantalla sobreviva a cada build; la comprobacion del permiso ya no se fia solo de `CGPreflightScreenCaptureAccess`
- **macos**: version 0.2.1
- **macos**: arreglados los submenus que parpadeaban y se cerraban: el menu pasa de `MenuBarExtra` a `NSStatusItem` + `NSMenu` que se construye una vez y actualiza los items en su sitio con cada tick de estadisticas
- **macos**: ventana «Connect» rediseñada (logo, cuatro celdas de codigo, estados conectando/error, enlace a Ajustes si falta el servidor) y Ajustes con la misma identidad de marca
- **macos**: logo de kagami como icono de la barra de menus (imagen plantilla con variantes por estado) e icono de la app `AppIcon.icns` generado desde `favicon.svg` con `scripts/make-icon.swift`
- **macos**: UI en el nuevo target `KagamiUI` con tests de que el menu no se reconstruye
- **server**: periodo de gracia de 60 s y `resume-room` con token para reconectar a la misma sala tras un corte; keepalive ping/pong cada 20 s
- **shared**: mensajes nuevos y retrocompatibles (`resume-room`, `ping`/`pong`, `room-resumed`, `peer-disconnected`, `peer-resumed`, `set-jitter-target`, `resumeToken` opcional), ver SPECS.md §6.1
- **web**: reconexion automatica de la señalizacion; reinicio de ICE real sobre la misma conexion antes de reconstruirla; fuera el recorte de bitrate al 85 %; detector de atascos que no mata una imagen estatica; modo pelicula (contentHint motion, 8 Mbps, buffer de 400 ms en la tele); encoder real en las estadisticas
- **macos**: nueva app nativa de barra de menus (ScreenCaptureKit + WebRTC con H.264 por VideoToolbox), con cambio de contenido en vivo, modo pelicula, audio del sistema y empaquetado `.app`/`.dmg`
- **macos**: paquete `KagamiVirtualDisplay` para usar la tele como pantalla extra (CGVirtualDisplay)
- **infra**: `apps/macos` fuera del contexto de Docker; Biome ignora la salida de compilacion de Swift
- **macos**: version 0.2.0, publicada como `kagami-0.2.0.dmg` en la release v0.2.0
- **docs**: SPECS.md §6.1, ronda 5 de docs/webrtc-quality.md y README de la app de macOS
