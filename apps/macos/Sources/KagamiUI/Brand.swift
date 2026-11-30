import AppKit
import KagamiCore
import SwiftUI

enum AppSettings {
	static let serverURLKey = "serverURL"
}

/// Paleta de marca (misma que la web).
enum Brand {
	static let ink = Color(hex: 0x0A0E0D)
	static let surface = Color(hex: 0x111716)
	static let surfaceRaised = Color(hex: 0x182120)
	static let surfaceHigh = Color(hex: 0x1F2A28)
	static let line = Color(hex: 0x253230)
	static let silver = Color(hex: 0xE9EFEC)
	static let muted = Color(hex: 0x7A8B86)
	static let faint = Color(hex: 0x4E5C58)
	static let mint = Color(hex: 0x6FD9B9)
	static let mintDim = Color(hex: 0x2A4B42)
	static let coral = Color(hex: 0xE8877A)

	static func display(_ size: CGFloat) -> Font { .system(size: size, weight: .semibold, design: .rounded) }
	static func mono(_ size: CGFloat, weight: Font.Weight = .semibold) -> Font {
		.system(size: size, weight: weight, design: .monospaced)
	}
}

extension Color {
	init(hex: UInt32) {
		self.init(
			red: Double((hex >> 16) & 0xFF) / 255,
			green: Double((hex >> 8) & 0xFF) / 255,
			blue: Double(hex & 0xFF) / 255)
	}
}

/// Geometria del logo (logo.svg, viewBox 48 recortado a x 6…42, y 7…43,2).
private enum MarkGeometry {
	static let originX = 6.0, originY = 7.0, size = 36.2
	static let top = CGRect(x: 9, y: 7, width: 30, height: 16)
	static let line = CGRect(x: 6, y: 24.4, width: 36, height: 1.4)
	static let bottom = CGRect(x: 9, y: 27.2, width: 30, height: 16)
	static let cornerRadius = 5.0
}

/// El logo de kagami: cuerpo plateado, linea tenue y reflejo en degradado menta.
struct KagamiMark: View {
	var body: some View {
		Canvas { context, canvasSize in
			let scale = canvasSize.width / MarkGeometry.size
			func rect(_ r: CGRect, radius: Double) -> Path {
				Path(
					roundedRect: CGRect(
						x: (r.minX - MarkGeometry.originX) * scale, y: (r.minY - MarkGeometry.originY) * scale,
						width: r.width * scale, height: r.height * scale),
					cornerRadius: radius * scale)
			}
			let bottom = MarkGeometry.bottom
			context.fill(rect(MarkGeometry.top, radius: MarkGeometry.cornerRadius), with: .color(Brand.silver))
			context.fill(rect(MarkGeometry.line, radius: 0.7), with: .color(Brand.silver.opacity(0.38)))
			context.fill(
				rect(bottom, radius: MarkGeometry.cornerRadius),
				with: .linearGradient(
					Gradient(colors: [Brand.mint.opacity(0.62), Brand.mint.opacity(0)]),
					startPoint: CGPoint(x: 0, y: (bottom.minY - MarkGeometry.originY) * scale),
					endPoint: CGPoint(x: 0, y: (bottom.maxY - MarkGeometry.originY) * scale)))
		}
		.aspectRatio(1, contentMode: .fit)
	}
}

/// Icono de la barra de menus: imagen plantilla (monocroma, macOS la tiñe)
/// dibujada con la geometria del SVG. Se dibuja en vez de cargar el SVG para
/// que funcione igual con `swift run` y con el .app, sin recursos.
enum MenuBarIcon {
	enum Variant: Hashable {
		/// Sin sesion: cuerpo en contorno.
		case idle
		/// Conectando: cuerpo macizo atenuado.
		case connecting
		case sharing
		/// Pausa: cuerpo macizo con dos barras recortadas.
		case paused
	}

	static func variant(for phase: SessionPhase) -> Variant {
		switch phase {
		case .sharing, .peerAway(_, paused: false): .sharing
		case .paused, .peerAway(_, paused: true), .reconnecting(_, paused: true): .paused
		case .connecting, .negotiating, .reconnecting: .connecting
		default: .idle
		}
	}

	@MainActor static func image(for variant: Variant) -> NSImage {
		let height: CGFloat = 18
		let image = NSImage(size: NSSize(width: height, height: height), flipped: true) { bounds in
			guard let context = NSGraphicsContext.current?.cgContext else { return false }
			draw(variant, in: context, scale: bounds.height / MarkGeometry.size)
			return true
		}
		image.isTemplate = true
		image.accessibilityDescription = "kagami"
		return image
	}

	private static func draw(_ variant: Variant, in context: CGContext, scale: CGFloat) {
		func frame(_ r: CGRect) -> CGRect {
			CGRect(
				x: (r.minX - MarkGeometry.originX) * scale, y: (r.minY - MarkGeometry.originY) * scale,
				width: r.width * scale, height: r.height * scale)
		}
		func roundedPath(_ r: CGRect, radius: CGFloat) -> CGPath {
			CGPath(roundedRect: r, cornerWidth: radius * scale, cornerHeight: radius * scale, transform: nil)
		}
		let black = NSColor.black
		let top = frame(MarkGeometry.top)

		switch variant {
		case .idle:
			let stroke = 3.0 * scale
			context.setStrokeColor(black.cgColor)
			context.setLineWidth(stroke)
			context.addPath(roundedPath(top.insetBy(dx: stroke / 2, dy: stroke / 2), radius: MarkGeometry.cornerRadius - 1.5))
			context.strokePath()
		case .connecting:
			context.setFillColor(black.withAlphaComponent(0.5).cgColor)
			context.addPath(roundedPath(top, radius: MarkGeometry.cornerRadius))
			context.fillPath()
		case .sharing, .paused:
			context.setFillColor(black.cgColor)
			context.addPath(roundedPath(top, radius: MarkGeometry.cornerRadius))
			context.fillPath()
		}

		if variant == .paused {
			context.setBlendMode(.clear)
			let barWidth = 3.2 * scale, barHeight = 8.0 * scale
			for dx in [-3.0, 3.0] {
				let bar = CGRect(
					x: top.midX + dx * scale - barWidth / 2, y: top.midY - barHeight / 2,
					width: barWidth, height: barHeight)
				context.addPath(CGPath(roundedRect: bar, cornerWidth: barWidth / 2, cornerHeight: barWidth / 2, transform: nil))
			}
			context.fillPath()
			context.setBlendMode(.normal)
		}

		context.setFillColor(black.withAlphaComponent(variant == .idle ? 0.45 : 0.6).cgColor)
		context.addPath(roundedPath(frame(MarkGeometry.line), radius: 0.7))
		context.fillPath()

		// Reflejo: degradado de opacidad, mas tenue en reposo.
		let bottom = frame(MarkGeometry.bottom)
		context.saveGState()
		context.addPath(roundedPath(bottom, radius: MarkGeometry.cornerRadius))
		context.clip()
		let peak: CGFloat = variant == .idle ? 0.4 : 0.6
		let colors = [CGColor(gray: 0, alpha: peak), CGColor(gray: 0, alpha: 0.04)] as CFArray
		if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceGray(), colors: colors, locations: [0, 1]) {
			context.drawLinearGradient(
				gradient, start: CGPoint(x: 0, y: bottom.minY), end: CGPoint(x: 0, y: bottom.maxY), options: [])
		}
		context.restoreGState()
	}
}
