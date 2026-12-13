import AppKit
import CoreVideo
import Foundation
import KagamiCore
import KagamiMedia

// --cursor-test: captura la pantalla real con ScreenCapture, coloca el cursor
// sobre un panel gris liso y alterna `setShowsCursor` en vivo (sin reiniciar el
// stream). Cuenta los pixeles del panel que se apartan de su gris: solo el
// cursor puede estar ahi.

final class LatestFrame: @unchecked Sendable {
	private let lock = NSLock()
	private var luma: [UInt8] = []
	private var size = (0, 0)
	private var count = 0

	func store(_ buffer: CVPixelBuffer) {
		CVPixelBufferLockBaseAddress(buffer, .readOnly)
		defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
		let width = CVPixelBufferGetWidthOfPlane(buffer, 0), height = CVPixelBufferGetHeightOfPlane(buffer, 0)
		let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
		guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) else { return }
		var copy = [UInt8](repeating: 0, count: width * height)
		for row in 0..<height { memcpy(&copy[row * width], base + row * stride, width) }
		lock.withLock {
			luma = copy
			size = (width, height)
			count += 1
		}
	}

	var snapshot: (luma: [UInt8], width: Int, height: Int, count: Int) {
		lock.withLock { (luma, size.0, size.1, count) }
	}
}

@MainActor
func runCursorTest() async -> Bool {
	guard CGPreflightScreenCaptureAccess() else {
		print("SKIP: no Screen Recording permission for this process")
		return true
	}
	_ = NSApplication.shared
	let displayID = CGMainDisplayID()
	let bounds = CGDisplayBounds(displayID)
	let original = CGEvent(source: nil)?.location ?? .zero
	// Desasocia el raton fisico para que nadie mueva el cursor durante la prueba.
	CGAssociateMouseAndMouseCursorPosition(0)
	// Un panel gris liso propio: el resto de la pantalla cambia (ventanas, video)
	// y taparia la diferencia del cursor.
	let panelRect = CGRect(x: bounds.minX + 200, y: bounds.minY + 200, width: 600, height: 300)
	let panel = NSWindow(
		contentRect: NSRect(x: panelRect.minX, y: bounds.height - panelRect.maxY, width: panelRect.width, height: panelRect.height),
		styleMask: .borderless, backing: .buffered, defer: false)
	panel.backgroundColor = NSColor(white: 0.5, alpha: 1)
	panel.level = .screenSaver
	panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
	panel.ignoresMouseEvents = true
	panel.hasShadow = false
	panel.hidesOnDeactivate = false
	panel.orderFrontRegardless()
	let point = CGPoint(x: panelRect.midX, y: panelRect.midY)
	CGWarpMouseCursorPosition(point)
	defer {
		CGWarpMouseCursorPosition(original)
		CGAssociateMouseAndMouseCursorPosition(1)
	}

	let sink = MediaSink()
	let frames = LatestFrame()
	sink.onVideoFrame = { frames.store($0) }
	let capture = ScreenCapture(
		sink: sink, canvasWidth: 1920, canvasHeight: 1080, mode: .movie, aspect: .auto, showsCursor: true
	) { error in print("capture stopped: \(error)") }
	do { try await capture.start(filter: try await ShareableDisplays.filter(for: displayID)) } catch {
		print("FAIL: start: \(error)")
		return false
	}

	func settled(_ label: String) async -> (luma: [UInt8], width: Int, height: Int) {
		// Se espera a frames nuevos tras el cambio; SCK solo emite si algo cambia.
		let before = frames.snapshot.count
		try? await Task.sleep(for: .milliseconds(1500))
		CGWarpMouseCursorPosition(point)
		try? await Task.sleep(for: .milliseconds(700))
		let shot = frames.snapshot
		print("\(label): \(shot.count - before) new frames, \(shot.width)x\(shot.height)")
		return (shot.luma, shot.width, shot.height)
	}

	let on1 = await settled("cursor on ")
	await capture.setShowsCursor(false)
	let off = await settled("cursor off (live update)")
	await capture.setShowsCursor(true)
	let on2 = await settled("cursor on again (live update)")
	await capture.stop()
	panel.close()

	// La pantalla entra en el lienzo 16:9 con bandas (aspecto "auto"): escala
	// uniforme y desplazamiento para centrarla.
	let scale = min(Double(on1.width) / bounds.width, Double(on1.height) / bounds.height)
	let offsetX = (Double(on1.width) - bounds.width * scale) / 2, offsetY = (Double(on1.height) - bounds.height * scale) / 2
	// Pixeles del interior del panel que se apartan de su gris (mediana): solo
	// el cursor puede estar ahi.
	func cursorPixels(_ shot: (luma: [UInt8], width: Int, height: Int)) -> (pixels: Int, gray: Int) {
		let x0 = Int(offsetX + (panelRect.minX - bounds.minX + 30) * scale), x1 = Int(offsetX + (panelRect.maxX - bounds.minX - 30) * scale)
		let y0 = Int(offsetY + (panelRect.minY - bounds.minY + 30) * scale), y1 = Int(offsetY + (panelRect.maxY - bounds.minY - 30) * scale)
		var values: [UInt8] = []
		for row in y0..<y1 { values.append(contentsOf: shot.luma[row * shot.width + x0..<row * shot.width + x1]) }
		let gray = Int(values.sorted()[values.count / 2])
		return (values.filter { abs(Int($0) - gray) > 40 }.count, gray)
	}
	let (onShot, offShot, backShot) = (cursorPixels(on1), cursorPixels(off), cursorPixels(on2))
	print("pixels off the panel gray: on=\(onShot.pixels) off=\(offShot.pixels) on-again=\(backShot.pixels) (panel luma \(onShot.gray)/\(offShot.gray)/\(backShot.gray))")
	let ok = onShot.pixels > 40 && offShot.pixels == 0 && backShot.pixels > 40
	print(ok ? "CURSOR PASS" : "CURSOR FAIL")
	return ok
}
