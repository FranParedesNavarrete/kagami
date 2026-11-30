import CoreGraphics
import Testing

@testable import KagamiCore

@Suite struct AspectGeometryTests {
	private let canvas = CGSize(width: 1920, height: 1080)
	private let laptop = CGSize(width: 1512, height: 982)  // 16:10
	private let uhd = CGSize(width: 1920, height: 1080)

	private func layout(_ mode: AspectMode, source: CGSize) -> AspectLayout {
		AspectGeometry.layout(mode: mode, canvas: canvas, source: source)
	}

	@Test func autoFitsEverythingWithBars() {
		let result = layout(.auto, source: laptop)
		#expect(result.sourceRect == CGRect(origin: .zero, size: laptop))
		// Mas estrecho que el lienzo: bandas a los lados, alto completo.
		#expect(result.destinationRect.height == 1080)
		#expect(result.destinationRect.width < 1920)
		#expect(result.destinationRect.midX == 960)
	}

	@Test func expandedCropsTheSourceToFillTheCanvas() {
		let result = layout(.expanded, source: laptop)
		#expect(result.destinationRect == CGRect(x: 0, y: 0, width: 1920, height: 1080))
		// Ancho completo y recorte vertical centrado, con la proporcion del lienzo.
		#expect(result.sourceRect.width == laptop.width)
		#expect(abs(result.sourceRect.width / result.sourceRect.height - 16.0 / 9.0) < 0.001)
		#expect(abs(result.sourceRect.midY - laptop.height / 2) < 0.001)
	}

	@Test func expandedOnAWideSourceCropsTheSides() {
		let ultrawide = CGSize(width: 3440, height: 1440)
		let result = layout(.expanded, source: ultrawide)
		#expect(result.sourceRect.height == 1440)
		#expect(abs(result.sourceRect.width / result.sourceRect.height - 16.0 / 9.0) < 0.001)
		#expect(abs(result.sourceRect.midX - ultrawide.width / 2) < 0.001)
	}

	@Test func sixteenNineStretchesTheWholeSourceOverTheWholeCanvas() {
		let result = layout(.ratio16x9, source: laptop)
		#expect(result.sourceRect == CGRect(origin: .zero, size: laptop))
		#expect(result.destinationRect == CGRect(x: 0, y: 0, width: 1920, height: 1080))
	}

	@Test func fixedRatiosUseTheBiggestCenteredBoxAndNeverCrop() {
		let wide = layout(.ratio21x9, source: uhd)
		#expect(wide.sourceRect == CGRect(origin: .zero, size: uhd))
		#expect(wide.destinationRect.width == 1920)
		#expect(abs(wide.destinationRect.height - 1920 * 9 / 21) <= 2)
		#expect(wide.destinationRect.midY == 540)

		let classic = layout(.ratio4x3, source: uhd)
		#expect(classic.sourceRect == CGRect(origin: .zero, size: uhd))
		#expect(classic.destinationRect.height == 1080)
		#expect(classic.destinationRect.width == 1440)
		#expect(classic.destinationRect.midX == 960)
	}

	@Test func boxesAreEvenSizedForTheEncoder() {
		for mode in AspectMode.allCases {
			let box = layout(mode, source: laptop).destinationRect
			#expect(Int(box.width) % 2 == 0 && Int(box.height) % 2 == 0)
		}
	}

	@Test func theCanvasSizeNeverChanges() {
		// El modo solo mueve rectangulos dentro del lienzo: el tamaño de salida es fijo.
		for mode in AspectMode.allCases {
			let box = layout(mode, source: laptop).destinationRect
			#expect(box.minX >= 0 && box.minY >= 0 && box.maxX <= 1920 && box.maxY <= 1080)
		}
	}

	@Test func degenerateSizesFallBackToTheFullCanvas() {
		let result = AspectGeometry.layout(mode: .expanded, canvas: canvas, source: .zero)
		#expect(result.destinationRect == CGRect(origin: .zero, size: canvas))
	}

	@Test func menuCoversEveryProtocolMode() {
		#expect(Set(AspectMode.allCases).count == 5)
		#expect(AspectGeometry.fixedRatio(of: .auto) == nil)
		#expect(AspectGeometry.fixedRatio(of: .expanded) == nil)
		#expect(AspectGeometry.fixedRatio(of: .ratio21x9) == 21.0 / 9.0)
	}
}
