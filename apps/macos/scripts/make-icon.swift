// Genera Resources/AppIcon.icns a partir de apps/web/public/favicon.svg.
// Uso: swift scripts/make-icon.swift <favicon.svg> <salida.icns>
import AppKit

guard CommandLine.arguments.count == 3,
	let svg = NSImage(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
else {
	FileHandle.standardError.write(Data("uso: make-icon.swift <favicon.svg> <salida.icns>\n".utf8))
	exit(1)
}
let output = CommandLine.arguments[2]

func render(pixels: Int) -> Data {
	let rep = NSBitmapImageRep(
		bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8, samplesPerPixel: 4,
		hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
	NSGraphicsContext.saveGraphicsState()
	NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
	NSGraphicsContext.current?.imageInterpolation = .high
	// Plantilla de iconos de macOS: el cuadrado ocupa 824 de 1024 y deja margen transparente.
	let inset = CGFloat(pixels) * 100 / 1024
	let side = CGFloat(pixels) - inset * 2
	svg.draw(in: NSRect(x: inset, y: inset, width: side, height: side))
	NSGraphicsContext.restoreGraphicsState()
	return rep.representation(using: .png, properties: [:])!
}

let iconset = FileManager.default.temporaryDirectory.appendingPathComponent("kagami-\(UUID().uuidString).iconset")
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: iconset) }

for base in [16, 32, 128, 256, 512] {
	try render(pixels: base).write(to: iconset.appendingPathComponent("icon_\(base)x\(base).png"))
	try render(pixels: base * 2).write(to: iconset.appendingPathComponent("icon_\(base)x\(base)@2x.png"))
}

let process = Process()
process.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
process.arguments = ["-c", "icns", iconset.path, "-o", output]
try process.run()
process.waitUntilExit()
exit(process.terminationStatus)
