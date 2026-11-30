import Foundation
@preconcurrency import WebRTC

/// Nivel H.264 anunciado en el SDP. libwebrtc anuncia 3.1 por defecto y a
/// ese nivel VideoToolbox limita 1080p a 13 fps; al pedirle 30 el encoder
/// falla (-12902) y libwebrtc cae en silencio a VP8 por software. Medido
/// en la prueba en proceso (kagami-selftest).
enum H264Level {
	/// 4.2 (0x2a) cubre 1080p hasta 64 fps; por encima hace falta 5.1 (0x33).
	static func hex(canvasWidth: Int, canvasHeight: Int) -> String {
		canvasWidth * canvasHeight > 1920 * 1088 ? "33" : "2a"
	}

	static func raise(_ info: RTCVideoCodecInfo, to level: String) -> RTCVideoCodecInfo {
		guard info.name == kRTCVideoCodecH264Name,
			let profile = info.parameters["profile-level-id"], profile.count == 6
		else { return info }
		var parameters = info.parameters
		parameters["profile-level-id"] = String(profile.prefix(4)) + level
		return RTCVideoCodecInfo(name: info.name, parameters: parameters)
	}
}

/// Envuelve la fabrica por defecto (VideoToolbox para H.264 en macOS)
/// anunciando el nivel H.264 adecuado al lienzo.
final class KagamiEncoderFactory: NSObject, RTCVideoEncoderFactory, @unchecked Sendable {
	private let base = RTCDefaultVideoEncoderFactory()
	private let level: String

	init(canvasWidth: Int, canvasHeight: Int) {
		level = H264Level.hex(canvasWidth: canvasWidth, canvasHeight: canvasHeight)
		super.init()
	}

	// La respuesta de la tele suele traer 42e01f (nivel 3.1) para SU lado de
	// recepcion; con level-asymmetry-allowed eso no limita lo que enviamos,
	// pero libwebrtc pasaria ese 3.1 al encoder. Se vuelve a subir aqui.
	func createEncoder(_ info: RTCVideoCodecInfo) -> RTCVideoEncoder? {
		base.createEncoder(H264Level.raise(info, to: level))
	}

	func supportedCodecs() -> [RTCVideoCodecInfo] {
		base.supportedCodecs().map { H264Level.raise($0, to: level) }
	}
}

/// libwebrtc cruza capacidades de envio y recepcion al generar la oferta:
/// el decodificador tiene que anunciar el mismo nivel o gana el 3.1.
final class KagamiDecoderFactory: NSObject, RTCVideoDecoderFactory, @unchecked Sendable {
	private let base = RTCDefaultVideoDecoderFactory()
	private let level: String

	init(canvasWidth: Int, canvasHeight: Int) {
		level = H264Level.hex(canvasWidth: canvasWidth, canvasHeight: canvasHeight)
		super.init()
	}

	func createDecoder(_ info: RTCVideoCodecInfo) -> RTCVideoDecoder? { base.createDecoder(info) }

	func supportedCodecs() -> [RTCVideoCodecInfo] {
		base.supportedCodecs().map { H264Level.raise($0, to: level) }
	}
}
