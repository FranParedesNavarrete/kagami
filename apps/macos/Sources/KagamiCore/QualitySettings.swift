import Foundation

// Equivalentes nativos de apps/web/src/lib/{quality,resolution,codec}.ts.

public enum CaptureMode: String, Codable, CaseIterable, Sendable {
	/// Peliculas y video: techo de bitrate alto, sin cursor.
	case movie
	/// Escritorio: detalle y texto, con cursor.
	case desktop

	public var defaultBitrate: Int {
		switch self {
		case .movie: 8_000_000
		case .desktop: 5_000_000
		}
	}

	public var framesPerSecond: Int { 30 }
	public var showsCursor: Bool { self == .desktop }
}

public enum ResolutionPreset: String, Codable, CaseIterable, Sendable {
	case p720
	case p1080
	/// Nativa con tope: el lienzo es siempre 16:9 y nunca pasa de 2560x1440.
	case nativeCapped

	/// Tamaño del lienzo FIJO de toda la sesion. `nativeSize` es el tamaño
	/// en pixeles de la fuente inicial.
	public func canvasSize(nativeWidth: Int, nativeHeight: Int) -> (width: Int, height: Int) {
		switch self {
		case .p720: return (1280, 720)
		case .p1080: return (1920, 1080)
		case .nativeCapped:
			// Se queda en 16:9 (la tele lo es) y par, como exige el encoder.
			let width = min(max(nativeWidth, 1280), 2560) & ~1
			let height = (width * 9 / 16) & ~1
			return (width, height)
		}
	}
}

public enum VideoCodecChoice: String, Codable, CaseIterable, Sendable {
	case h264
	case vp8

	public var mimeType: String {
		switch self {
		case .h264: "video/H264"
		case .vp8: "video/VP8"
		}
	}

	public var fallback: VideoCodecChoice { self == .h264 ? .vp8 : .h264 }
}

public enum BitrateCeiling: String, Codable, CaseIterable, Sendable {
	/// Segun el modo (Movie 8 Mbps, Desktop 5 Mbps).
	case automatic
	case mbps2_5
	case mbps5
	case mbps8
	case mbps12

	public func bitsPerSecond(for mode: CaptureMode) -> Int {
		switch self {
		case .automatic: mode.defaultBitrate
		case .mbps2_5: 2_500_000
		case .mbps5: 5_000_000
		case .mbps8: 8_000_000
		case .mbps12: 12_000_000
		}
	}
}

public struct QualitySettings: Codable, Equatable, Sendable {
	public var mode: CaptureMode = .desktop
	public var resolution: ResolutionPreset = .p1080
	public var bitrate: BitrateCeiling = .automatic
	// H.264 primero (VideoToolbox por hardware), VP8 de respaldo.
	public var codec: VideoCodecChoice = .h264
	public var includeSystemAudio: Bool = true

	public init() {}

	public var maxBitrate: Int { bitrate.bitsPerSecond(for: mode) }
}
