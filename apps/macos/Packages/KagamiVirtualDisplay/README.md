# KagamiVirtualDisplay

Crea una pantalla virtual en macOS para que kagami capture y envie a la TV
un escritorio extra, sin tocar la pantalla real. La pantalla existe mientras
viva el objeto `VirtualDisplay`: al liberarlo, macOS la elimina.

```swift
let display = try VirtualDisplay(config: VirtualDisplayConfig(width: 1920, height: 1080))
print(display.displayID)  // CGDirectDisplayID, listo para ScreenCaptureKit
```

API publica: `VirtualDisplayConfig`, `VirtualDisplayError`, `VirtualDisplay`
(`displayID`, `config`, `init(config:)`), mas `VirtualDisplay.isSupported`,
`VirtualDisplay.mode`, `VirtualDisplayMode` y `apply(mode:)`.

## Demo

`swift run vdisplay-demo` crea una pantalla 1920x1080, comprueba con
`CGGetActiveDisplayList` y `CGDisplayPixelsWide` que aparece con el tamano
correcto, cambia de modo, la libera y comprueba que desaparece.

## API privada

Usa `CGVirtualDisplay`, `CGVirtualDisplayDescriptor`, `CGVirtualDisplayMode` y
`CGVirtualDisplaySettings`, de CoreGraphics. **Es API privada**: no esta
documentada por Apple, por lo que

- una app que la use **no puede ir a la Mac App Store**;
- **puede romperse en cualquier actualizacion de macOS** (por eso existe
  `VirtualDisplay.isSupported` y `init` lanza `.unsupported` si faltan las clases);
- es la misma tecnica que usan DeskPad y BetterDisplay.

Las declaraciones de las clases privadas estan en
`Sources/CVirtualDisplay/KGVirtualDisplayHandle.m`; Swift solo ve el
envoltorio `KGVirtualDisplayHandle`.

## Resolucion fija

Con `hiDPI: true`, `width`/`height` son el tamano logico y los pixeles reales
son el doble (3840x2160 para 1920x1080).

Para kagami la resolucion debe mantenerse fija durante todo el stream: el
decodificador de la TV no tolera cambios de resolucion a mitad de transmision.
Por eso la app debe crear la pantalla con la resolucion final y no llamar a
`apply(mode:)` mientras haya una sesion activa; macOS tambien puede cambiar el
modo si el usuario toca Ajustes de Pantallas.

## Limitaciones

- El tamano fisico se deriva de 110 PPI; solo afecta a la escala sugerida.
- Se reserva un maximo de 4K (o el doble de la config si es mayor) para poder
  cambiar de modo sin recrear la pantalla.
- vendorID/productID/serial son fijos: dos pantallas simultaneas se
  distinguen solo por su `displayID`, y macOS puede recordar su disposicion.
