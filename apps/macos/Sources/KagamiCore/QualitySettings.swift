import Foundation

// Equivalentes nativos de apps/web/src/lib/{quality,resolution,codec}.ts.

public enum CaptureMode: String, Codable, CaseIterable, Sendable {
	/// Peliculas y video: techo de bitrate alto.
	case movie
	/// Escritorio: detalle y texto.
	case desktop

	public var defaultBitrate: Int {
		switch self {
		case .movie: 8_000_000
		case .desktop: 5_000_000
		}
	}

	public var framesPerSecond: Int { 30 }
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

/// De donde sale el audio que se manda a la tele (equivalente de `audioSource.ts`).
public enum AudioSourceChoice: Codable, Equatable, Hashable, Sendable {
	/// Audio del sistema capturado por ScreenCaptureKit, sin instalar nada.
	case system
	/// Cualquier dispositivo de entrada de CoreAudio, p. ej. BlackHole 2ch.
	/// El `uid` es estable entre arranques; el nombre solo se guarda para
	/// poder mostrarlo cuando el dispositivo no esta conectado.
	case device(uid: String, name: String)
	case none

	private enum CodingKeys: String, CodingKey { case kind, uid, name }

	public init(from decoder: Decoder) throws {
		let container = try decoder.container(keyedBy: CodingKeys.self)
		switch try container.decode(String.self, forKey: .kind) {
		case "device":
			self = .device(
				uid: try container.decode(String.self, forKey: .uid),
				name: try container.decodeIfPresent(String.self, forKey: .name) ?? "")
		case "none": self = .none
		default: self = .system
		}
	}

	public func encode(to encoder: Encoder) throws {
		var container = encoder.container(keyedBy: CodingKeys.self)
		switch self {
		case .system: try container.encode("system", forKey: .kind)
		case .none: try container.encode("none", forKey: .kind)
		case .device(let uid, let name):
			try container.encode("device", forKey: .kind)
			try container.encode(uid, forKey: .uid)
			try container.encode(name, forKey: .name)
		}
	}

	public var deviceUID: String? {
		if case .device(let uid, _) = self { uid } else { nil }
	}
}

public struct QualitySettings: Codable, Equatable, Sendable {
	public var mode: CaptureMode = .desktop
	public var resolution: ResolutionPreset = .p1080
	public var bitrate: BitrateCeiling = .automatic
	// H.264 primero (VideoToolbox por hardware), VP8 de respaldo.
	public var codec: VideoCodecChoice = .h264
	public var audioSource: AudioSourceChoice = .system
	public var aspect: AspectMode = .auto
	public var showsCursor = true
	/// Con audio del sistema: lo que se manda a la tele deja de oirse en este Mac.
	public var muteLocalAudio = false

	public init() {}

	public var maxBitrate: Int { bitrate.bitsPerSecond(for: mode) }

	private enum CodingKeys: String, CodingKey {
		case mode, resolution, bitrate, codec, audioSource, aspect, showsCursor, muteLocalAudio
		// Version 0.2.x: interruptor de audio del sistema.
		case includeSystemAudio
	}

	// Tolerante: los ajustes guardados por versiones anteriores no tienen
	// los campos nuevos y no deben perderse.
	public init(from decoder: Decoder) throws {
		self.init()
		let container = try decoder.container(keyedBy: CodingKeys.self)
		mode = try container.decodeIfPresent(CaptureMode.self, forKey: .mode) ?? mode
		resolution = try container.decodeIfPresent(ResolutionPreset.self, forKey: .resolution) ?? resolution
		bitrate = try container.decodeIfPresent(BitrateCeiling.self, forKey: .bitrate) ?? bitrate
		codec = try container.decodeIfPresent(VideoCodecChoice.self, forKey: .codec) ?? codec
		aspect = try container.decodeIfPresent(AspectMode.self, forKey: .aspect) ?? aspect
		showsCursor = try container.decodeIfPresent(Bool.self, forKey: .showsCursor) ?? showsCursor
		muteLocalAudio = try container.decodeIfPresent(Bool.self, forKey: .muteLocalAudio) ?? muteLocalAudio
		if let source = try container.decodeIfPresent(AudioSourceChoice.self, forKey: .audioSource) {
			audioSource = source
		} else if let included = try container.decodeIfPresent(Bool.self, forKey: .includeSystemAudio) {
			audioSource = included ? .system : .none
		}
	}

	public func encode(to encoder: Encoder) throws {
		var container = encoder.container(keyedBy: CodingKeys.self)
		try container.encode(mode, forKey: .mode)
		try container.encode(resolution, forKey: .resolution)
		try container.encode(bitrate, forKey: .bitrate)
		try container.encode(codec, forKey: .codec)
		try container.encode(audioSource, forKey: .audioSource)
		try container.encode(aspect, forKey: .aspect)
		try container.encode(showsCursor, forKey: .showsCursor)
		try container.encode(muteLocalAudio, forKey: .muteLocalAudio)
	}
}
