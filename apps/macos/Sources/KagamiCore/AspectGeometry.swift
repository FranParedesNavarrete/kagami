import CoreGraphics
import Foundation

/// Rectangulos de captura para cada modo de aspecto, dentro del lienzo FIJO de
/// la sesion. Reproduce la semantica de `apps/web/src/lib/aspect.ts` (la tele
/// es 16:9, igual que el lienzo) pero aplicada en el origen, de modo que
/// funcione con cualquier codec: la web la aplica con CSS en la tele y eso no
/// funciona en la LG cuando decodifica H.264 por hardware.
public struct AspectLayout: Equatable, Sendable {
	/// Parte de la fuente que se captura, en puntos desde su esquina superior izquierda.
	public var sourceRect: CGRect
	/// Donde se pinta dentro del lienzo, en pixeles del lienzo.
	public var destinationRect: CGRect

	public init(sourceRect: CGRect, destinationRect: CGRect) {
		self.sourceRect = sourceRect
		self.destinationRect = destinationRect
	}
}

public enum AspectGeometry {
	/// Proporcion de los modos fijos (nil en auto/expanded).
	public static func fixedRatio(of mode: AspectMode) -> Double? {
		switch mode {
		case .auto, .expanded: nil
		case .ratio16x9: 16.0 / 9.0
		case .ratio21x9: 21.0 / 9.0
		case .ratio4x3: 4.0 / 3.0
		}
	}

	public static func layout(mode: AspectMode, canvas: CGSize, source: CGSize) -> AspectLayout {
		let fullSource = CGRect(origin: .zero, size: source)
		let fullCanvas = CGRect(origin: .zero, size: canvas)
		guard source.width > 0, source.height > 0, canvas.width > 0, canvas.height > 0 else {
			return AspectLayout(sourceRect: fullSource, destinationRect: fullCanvas)
		}
		let canvasRatio = canvas.width / canvas.height
		let sourceRatio = source.width / source.height

		switch mode {
		case .auto:
			// contain: se ve todo, proporcion real, franjas si hace falta.
			return AspectLayout(sourceRect: fullSource, destinationRect: fitted(ratio: sourceRatio, in: canvas))
		case .expanded:
			// cover: llena el lienzo con proporcion real y recorta los bordes;
			// es el unico modo donde se pierde contenido, a proposito.
			let crop: CGSize =
				sourceRatio > canvasRatio
				? CGSize(width: source.height * canvasRatio, height: source.height)
				: CGSize(width: source.width, height: source.width / canvasRatio)
			let cropRect = CGRect(
				x: (source.width - crop.width) / 2, y: (source.height - crop.height) / 2,
				width: crop.width, height: crop.height)
			return AspectLayout(sourceRect: cropRect, destinationRect: fullCanvas)
		case .ratio16x9, .ratio21x9, .ratio4x3:
			// fill dentro de la caja del ratio: se ve todo, se deforma a proposito.
			let ratio = fixedRatio(of: mode) ?? canvasRatio
			return AspectLayout(sourceRect: fullSource, destinationRect: fitted(ratio: ratio, in: canvas))
		}
	}

	/// La caja de esa proporcion mas grande que cabe en `canvas`, centrada y
	/// con tamaño par (el encoder exige dimensiones pares).
	static func fitted(ratio: Double, in canvas: CGSize) -> CGRect {
		var width = canvas.width
		var height = width / ratio
		if height > canvas.height {
			height = canvas.height
			width = height * ratio
		}
		width = (width / 2).rounded() * 2
		height = (height / 2).rounded() * 2
		return CGRect(
			x: ((canvas.width - width) / 2).rounded(.down), y: ((canvas.height - height) / 2).rounded(.down),
			width: width, height: height)
	}
}
