# Cambios

## 2026-11-30
- **server**: periodo de gracia de 60 s y `resume-room` con token para reconectar a la misma sala tras un corte; keepalive ping/pong cada 20 s
- **shared**: mensajes nuevos y retrocompatibles (`resume-room`, `ping`/`pong`, `room-resumed`, `peer-disconnected`, `peer-resumed`, `set-jitter-target`, `resumeToken` opcional), ver SPECS.md §6.1
- **web**: reconexion automatica de la señalizacion; reinicio de ICE real sobre la misma conexion antes de reconstruirla; fuera el recorte de bitrate al 85 %; detector de atascos que no mata una imagen estatica; modo pelicula (contentHint motion, 8 Mbps, buffer de 400 ms en la tele); encoder real en las estadisticas
- **macos**: nueva app nativa de barra de menus (ScreenCaptureKit + WebRTC con H.264 por VideoToolbox), con cambio de contenido en vivo, modo pelicula, audio del sistema y empaquetado `.app`/`.dmg`
- **macos**: paquete `KagamiVirtualDisplay` para usar la tele como pantalla extra (CGVirtualDisplay)
- **infra**: `apps/macos` fuera del contexto de Docker; Biome ignora la salida de compilacion de Swift
- **macos**: version 0.2.0, publicada como `kagami-0.2.0.dmg` en la release v0.2.0
- **docs**: SPECS.md §6.1, ronda 5 de docs/webrtc-quality.md y README de la app de macOS
