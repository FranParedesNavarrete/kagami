import CoreGraphics
import Foundation
import KagamiVirtualDisplay

// Crea una pantalla virtual 1920x1080, comprueba que aparece con el
// tamano correcto, espera ~3 s, la libera y comprueba que desaparece.

func activeDisplays() -> [CGDirectDisplayID] {
	var count: UInt32 = 0
	CGGetActiveDisplayList(0, nil, &count)
	var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
	CGGetActiveDisplayList(count, &ids, &count)
	return Array(ids.prefix(Int(count)))
}

// CoreGraphics necesita el run loop para procesar los cambios de pantalla.
func pump(_ seconds: TimeInterval) {
	RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds))
}

func waitUntil(timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
	let deadline = Date(timeIntervalSinceNow: timeout)
	while Date() < deadline {
		if condition() { return true }
		pump(0.1)
	}
	return condition()
}

func check(_ ok: Bool, _ message: String) -> Bool {
	print((ok ? "OK   " : "FALLO"), message)
	return ok
}

var allOK = true
print("isSupported:", VirtualDisplay.isSupported)
print("pantallas antes:", activeDisplays())

var display: VirtualDisplay?
do {
	display = try VirtualDisplay(config: VirtualDisplayConfig(width: 1920, height: 1080, name: "kagami demo"))
} catch {
	print("FALLO no se pudo crear:", error)
	exit(1)
}

// defer no vale en codigo de nivel superior; se libera siempre antes de salir.
let id = display!.displayID
print("displayID:", id)

let appeared = waitUntil(timeout: 5) { activeDisplays().contains(id) }
allOK = check(appeared, "aparece en CGGetActiveDisplayList") && allOK
// En no-hiDPI los pixeles coinciden con el tamano logico.
let w = CGDisplayPixelsWide(id), h = CGDisplayPixelsHigh(id)
allOK = check(w == 1920 && h == 1080, "tamano en pixeles \(w)x\(h) (esperado 1920x1080)") && allOK

pump(1.5)

// Cambio de modo (extra, no forma parte del contrato de la app).
do {
	try display!.apply(mode: VirtualDisplayMode(width: 1280, height: 720))
	let changed = waitUntil(timeout: 5) { CGDisplayPixelsWide(id) == 1280 }
	allOK = check(changed, "apply(mode:) -> \(CGDisplayPixelsWide(id))x\(CGDisplayPixelsHigh(id))") && allOK
} catch {
	allOK = check(false, "apply(mode:) lanzo \(error)") && allOK
}
pump(1.5)

display = nil  // libera la pantalla
let gone = waitUntil(timeout: 5) { !activeDisplays().contains(id) }
allOK = check(gone, "desaparece tras liberar") && allOK
print("pantallas despues:", activeDisplays())

print(allOK ? "RESULTADO: OK" : "RESULTADO: FALLO")
exit(allOK ? 0 : 1)
