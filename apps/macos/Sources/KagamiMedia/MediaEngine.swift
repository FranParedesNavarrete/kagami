import CoreMedia
import CoreVideo
import Foundation
import KagamiAudioBridge
import KagamiCore
@preconcurrency import WebRTC

/// Estadisticas de emision, ya digeridas, para el menu.
public struct StreamStats: Equatable, Sendable {
	public var codec: String = "?"
	public var encoder: String = "?"
	public var width: Int = 0
	public var height: Int = 0
	public var fps: Double = 0
	public var kbps: Int = 0
	public var limitationReason: String = "none"
	/// Cortes del audio (el buffer se vacio con audio sonando) y recortes
	/// bruscos por exceso de acumulacion: diagnostico del audio de sistema.
	public var audioUnderruns: Int = 0
	public var audioTrims: Int = 0

	public init() {}

	public var summary: String {
		let size = width > 0 ? "\(width)x\(height)" : "?"
		var line = "\(codec) · \(encoder) · \(size) · \(Int(fps.rounded())) fps · \(kbps) kbps"
		if audioUnderruns > 0 || audioTrims > 0 {
			line += " · audio cuts \(audioUnderruns)/\(audioTrims)"
		}
		return line
	}
}

public enum MediaError: Error, LocalizedError {
	case noSupportedCodec
	case offerFailed(String)

	public var errorDescription: String? {
		switch self {
		case .noSupportedCodec: "Neither H.264 nor VP8 is available in this WebRTC build."
		case .offerFailed(let reason): reason
		}
	}
}

/// Inyecta frames de ScreenCaptureKit en libwebrtc. libwebrtc admite
/// `capturer(_:didCapture:)` desde cualquier hilo.
public final class VideoFrameInjector: @unchecked Sendable {
	private let source: RTCVideoSource
	private let capturer: RTCVideoCapturer

	init(source: RTCVideoSource) {
		self.source = source
		self.capturer = RTCVideoCapturer(delegate: source)
	}

	public func push(_ pixelBuffer: CVPixelBuffer, timestampNs: Int64) {
		let buffer = RTCCVPixelBuffer(pixelBuffer: pixelBuffer)
		let frame = RTCVideoFrame(buffer: buffer, rotation: ._0, timeStampNs: timestampNs)
		source.capturer(capturer, didCapture: frame)
	}
}

public enum IceState: Sendable, Equatable {
	case connected, disconnected, failed
}

/// Una fabrica de libwebrtc por sesion: el dispositivo de audio inyectado
/// y las pistas viven lo mismo que ella; solo la PeerConnection se recrea
/// ante un restart-ice.
@MainActor
public final class MediaEngine {
	public let canvasWidth: Int
	public let canvasHeight: Int
	public let audioDevice = KGMSystemAudioDevice()
	public let injector: VideoFrameInjector

	private let settings: QualitySettings
	private let factory: RTCPeerConnectionFactory
	private let videoTrack: RTCVideoTrack
	private let audioTrack: RTCAudioTrack

	/// `audioProcessing` reactiva AEC/AGC/supresion de ruido/filtro paso alto de
	/// libwebrtc (solo para comparar en `kagami-selftest`).
	public init(
		settings: QualitySettings, canvasWidth: Int, canvasHeight: Int, audioProcessing: Bool = false
	) {
		self.settings = settings
		self.canvasWidth = canvasWidth
		self.canvasHeight = canvasHeight
		// Por debajo usa VideoToolbox para H.264 en macOS.
		factory = KGMMakePeerConnectionFactory(
			KagamiEncoderFactory(canvasWidth: canvasWidth, canvasHeight: canvasHeight),
			KagamiDecoderFactory(canvasWidth: canvasWidth, canvasHeight: canvasHeight),
			audioDevice
		)
		let videoSource = factory.videoSource()
		// Tamaño y fps fijos desde el primer frame: un cambio de resolucion
		// a mitad de stream congela el decodificador de la tele.
		videoSource.adaptOutputFormat(
			toWidth: Int32(canvasWidth), height: Int32(canvasHeight),
			fps: Int32(settings.mode.framesPerSecond))
		injector = VideoFrameInjector(source: videoSource)
		videoTrack = factory.videoTrack(with: videoSource, trackId: "kagami-video")
		// KAGAMI_AUDIO_PROCESSING=1 reactiva el procesado de voz (comparativas de selftest).
		let processing = audioProcessing || ProcessInfo.processInfo.environment["KAGAMI_AUDIO_PROCESSING"] == "1"
		audioTrack = factory.audioTrack(
			with: factory.audioSource(with: Self.audioConstraints(processing: processing)),
			trackId: "kagami-audio")
		setAudio(enabled: settings.audioSource != .none)
	}

	// Sin constraints libwebrtc aplica AEC, AGC, supresion de ruido y filtro
	// paso alto: pensados para voz, destrozan musica y audio de sistema
	// (suena robotico y con bombeo). Misma razon que RAW_AUDIO_CONSTRAINTS
	// del emisor web (docs/audio-source.md).
	static func audioConstraints(processing: Bool) -> RTCMediaConstraints? {
		if processing { return nil }
		let off = kRTCMediaConstraintsValueFalse
		return RTCMediaConstraints(
			mandatoryConstraints: [
				"googEchoCancellation": off, "googAutoGainControl": off,
				"googNoiseSuppression": off, "googHighpassFilter": off,
			], optionalConstraints: nil)
	}

	public func setAudio(enabled: Bool) {
		audioDevice.muted = !enabled
		audioTrack.isEnabled = enabled
	}

	public func makePeer(
		onCandidate: @escaping @Sendable (ICECandidate) -> Void,
		onConnectionChange: @escaping @Sendable (IceState) -> Void
	) throws -> MirrorPeer {
		try MirrorPeer(
			factory: factory, videoTrack: videoTrack, audioTrack: audioTrack,
			settings: settings, onCandidate: onCandidate, onConnectionChange: onConnectionChange)
	}
}

private final class PeerObserver: NSObject, RTCPeerConnectionDelegate, @unchecked Sendable {
	let onCandidate: @Sendable (ICECandidate) -> Void
	let onConnectionChange: @Sendable (IceState) -> Void

	init(
		onCandidate: @escaping @Sendable (ICECandidate) -> Void,
		onConnectionChange: @escaping @Sendable (IceState) -> Void
	) {
		self.onCandidate = onCandidate
		self.onConnectionChange = onConnectionChange
	}

	func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}
	func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
	func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
	func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}
	func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {}
	func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
	func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {}

	func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {
		switch newState {
		case .connected, .completed: onConnectionChange(.connected)
		case .disconnected: onConnectionChange(.disconnected)
		case .failed: onConnectionChange(.failed)
		default: break
		}
	}

	func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {
		onCandidate(
			ICECandidate(
				candidate: candidate.sdp,
				sdpMid: candidate.sdpMid,
				sdpMLineIndex: Int(candidate.sdpMLineIndex),
				usernameFragment: nil))
	}
}

/// Una RTCPeerConnection de solo envio con las reglas de kagami: solo
/// H.264/VP8, resolucion fija, Opus estereo a 128 kbps, sin STUN/TURN.
@MainActor
public final class MirrorPeer {
	private let pc: RTCPeerConnection
	private let observer: PeerObserver
	private let videoSender: RTCRtpSender
	private let settings: QualitySettings
	private var pendingIce: [RTCIceCandidate] = []
	private var hasRemoteDescription = false
	private var lastBytes: Int = 0
	private var lastStatsTime: Date?

	init(
		factory: RTCPeerConnectionFactory,
		videoTrack: RTCVideoTrack,
		audioTrack: RTCAudioTrack,
		settings: QualitySettings,
		onCandidate: @escaping @Sendable (ICECandidate) -> Void,
		onConnectionChange: @escaping @Sendable (IceState) -> Void
	) throws {
		self.settings = settings
		let config = RTCConfiguration()
		config.iceServers = []  // solo candidatos host: LAN/tailnet, sin STUN ni TURN
		config.sdpSemantics = .unifiedPlan
		config.continualGatheringPolicy = .gatherContinually
		let observer = PeerObserver(onCandidate: onCandidate, onConnectionChange: onConnectionChange)
		let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
		guard let pc = factory.peerConnection(with: config, constraints: constraints, delegate: observer) else {
			throw MediaError.offerFailed("RTCPeerConnection could not be created")
		}
		self.pc = pc
		self.observer = observer

		let videoInit = RTCRtpTransceiverInit()
		videoInit.direction = .sendOnly
		videoInit.streamIds = ["kagami"]
		guard let videoTransceiver = pc.addTransceiver(with: videoTrack, init: videoInit) else {
			throw MediaError.offerFailed("video transceiver could not be added")
		}
		videoSender = videoTransceiver.sender
		try Self.applyCodecPreferences(videoTransceiver, factory: factory, preferred: settings.codec)
		Self.applyVideoParameters(videoSender, settings: settings)

		let audioInit = RTCRtpTransceiverInit()
		audioInit.direction = .sendOnly
		audioInit.streamIds = ["kagami"]
		if let audioTransceiver = pc.addTransceiver(with: audioTrack, init: audioInit) {

			let parameters = audioTransceiver.sender.parameters
			parameters.encodings.first?.maxBitrateBps = NSNumber(value: SDPTools.audioMaxBitrate)
			audioTransceiver.sender.parameters = parameters
		}
	}

	// H.264 y VP8 (mas rtx/red/fec) y NADA mas: la tele se queda en negro con
	// VP9/AV1 (docs/webrtc-codec.md). Dentro de H.264 los perfiles baseline
	// van primero, los que decodifica cualquier tele.
	private static func applyCodecPreferences(
		_ transceiver: RTCRtpTransceiver, factory: RTCPeerConnectionFactory, preferred: VideoCodecChoice
	) throws {
		let capabilities = factory.rtpSenderCapabilities(forKind: kRTCMediaStreamTrackKindVideo)
		let aux: Set<String> = ["rtx", "red", "ulpfec", "flexfec-03"]
		func isCodec(_ capability: RTCRtpCodecCapability, _ choice: VideoCodecChoice) -> Bool {
			capability.mimeType.lowercased() == choice.mimeType.lowercased()
		}
		var primary = capabilities.codecs.filter { isCodec($0, preferred) }
		var secondary = capabilities.codecs.filter { isCodec($0, preferred.fallback) }
		guard !primary.isEmpty || !secondary.isEmpty else { throw MediaError.noSupportedCodec }
		func baselineFirst(_ list: inout [RTCRtpCodecCapability]) {
			list.sort {
				let a = ($0.parameters["profile-level-id"] ?? "").lowercased().hasPrefix("42")
				let b = ($1.parameters["profile-level-id"] ?? "").lowercased().hasPrefix("42")
				return a && !b
			}
		}
		baselineFirst(&primary)
		baselineFirst(&secondary)
		let extras = capabilities.codecs.filter { aux.contains($0.name.lowercased()) }
		var error: NSError?
		if !KGMSetCodecPreferences(transceiver, primary + secondary + extras, &error) {
			throw MediaError.offerFailed(error?.localizedDescription ?? "setCodecPreferences failed")
		}
	}

	// maintain-resolution + escala 1: el encoder jamas cambia de tamaño.
	private static func applyVideoParameters(_ sender: RTCRtpSender, settings: QualitySettings) {
		let parameters = sender.parameters
		if let encoding = parameters.encodings.first {
			encoding.maxBitrateBps = NSNumber(value: settings.maxBitrate)
			encoding.minBitrateBps = NSNumber(value: min(settings.maxBitrate / 4, 1_500_000))
			encoding.maxFramerate = NSNumber(value: settings.mode.framesPerSecond)
			encoding.scaleResolutionDownBy = NSNumber(value: 1.0)
		}
		parameters.degradationPreference = NSNumber(
			value: RTCDegradationPreference.maintainResolution.rawValue)
		sender.parameters = parameters
	}

	public func createOffer() async throws -> SessionDescription {
		let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
		let offer = try await pc.offer(for: constraints)
		let sdp = SDPTools.withStereoOpus(offer.sdp)
		try await pc.setLocalDescription(RTCSessionDescription(type: .offer, sdp: sdp))
		// Arranque del estimador de ancho de banda cerca del techo: en LAN
		// evita varios segundos a baja calidad.
		let ceiling = settings.maxBitrate
		_ = pc.setBweMinBitrateBps(nil, currentBitrateBps: NSNumber(value: ceiling / 2), maxBitrateBps: NSNumber(value: ceiling))
		return SessionDescription(type: .offer, sdp: sdp)
	}

	/// ICE restart REAL sobre la misma PeerConnection (candidatos nuevos,
	/// mismas pistas y mismo DTLS): el decodificador de la tele ni se entera.
	public func createRestartOffer() async throws -> SessionDescription {
		pc.restartIce()
		let offer = try await pc.offer(for: RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil))
		let sdp = SDPTools.withStereoOpus(offer.sdp)
		try await pc.setLocalDescription(RTCSessionDescription(type: .offer, sdp: sdp))
		return SessionDescription(type: .offer, sdp: sdp)
	}

	public func setRemoteAnswer(_ description: SessionDescription) async throws {
		try await pc.setRemoteDescription(RTCSessionDescription(type: .answer, sdp: description.sdp))
		hasRemoteDescription = true
		for candidate in pendingIce.splice() { try? await pc.add(candidate) }
	}

	// Un candidate antes de setRemoteDescription falla: se encola.
	public func addRemoteCandidate(_ candidate: ICECandidate) {
		let rtc = RTCIceCandidate(
			sdp: candidate.candidate,
			sdpMLineIndex: Int32(candidate.sdpMLineIndex ?? 0),
			sdpMid: candidate.sdpMid)
		if hasRemoteDescription {
			Task { try? await pc.add(rtc) }
		} else {
			pendingIce.append(rtc)
		}
	}

	/// El techo de bitrate es lo unico que se toca en vivo.
	public func updateBitrate(_ bitsPerSecond: Int) {
		let parameters = videoSender.parameters
		parameters.encodings.first?.maxBitrateBps = NSNumber(value: bitsPerSecond)
		videoSender.parameters = parameters
	}

	/// Codecs de envio negociados, en orden (diagnostico).
	public var sendCodecs: [String] {
		videoSender.parameters.codecs.map { "\($0.name)/\($0.payloadType)" }
	}

	public func close() {
		pc.close()
	}

	/// Contadores crudos de la pista de audio saliente (diagnostico).
	public func audioDebugStats() async -> String {
		await withCheckedContinuation { continuation in
			pc.statistics { report in
				var parts: [String] = []
				for (_, stat) in report.statistics where stat.type == "media-source" && (stat.values["kind"] as? String) == "audio" {
					for (key, value) in stat.values.sorted(by: { $0.key < $1.key }) where key != "kind" && key != "trackIdentifier" { parts.append("src.\(key)=\(value)") }
				}
				for (_, stat) in report.statistics where stat.type == "outbound-rtp" && (stat.values["kind"] as? String) == "audio" {
					for (key, value) in stat.values.sorted(by: { $0.key < $1.key }) {
						if ["packetsSent", "bytesSent", "totalSamplesDuration", "totalAudioEnergy", "targetBitrate", "headerBytesSent", "totalPacketSendDelay"].contains(key) { parts.append("\(key)=\(value)") }
					}
				}
				continuation.resume(returning: parts.joined(separator: " "))
			}
		}
	}

	public func stats() async -> StreamStats {
		let snapshot: RawStats = await withCheckedContinuation { continuation in
			pc.statistics { report in
				continuation.resume(returning: RawStats(report))
			}
		}
		var result = StreamStats()
		result.codec = snapshot.codec
		result.encoder = snapshot.encoder
		result.width = snapshot.width
		result.height = snapshot.height
		result.fps = snapshot.fps
		result.limitationReason = snapshot.limitation
		let now = Date()
		if let last = lastStatsTime, snapshot.bytesSent >= lastBytes {
			let seconds = now.timeIntervalSince(last)
			if seconds > 0 { result.kbps = Int(Double(snapshot.bytesSent - lastBytes) * 8 / seconds / 1000) }
		}
		lastBytes = snapshot.bytesSent
		lastStatsTime = now
		return result
	}
}

private struct RawStats: Sendable {
	var codec = "?"
	var encoder = "?"
	var width = 0
	var height = 0
	var fps = 0.0
	var bytesSent = 0
	var limitation = "none"

	init(_ report: RTCStatisticsReport) {
		var codecId: String?
		for (_, stat) in report.statistics where stat.type == "outbound-rtp" {
			guard (stat.values["kind"] as? String) == "video" || (stat.values["mediaType"] as? String) == "video" else { continue }
			codecId = stat.values["codecId"] as? String
			encoder = (stat.values["encoderImplementation"] as? String) ?? "?"
			width = (stat.values["frameWidth"] as? NSNumber)?.intValue ?? 0
			height = (stat.values["frameHeight"] as? NSNumber)?.intValue ?? 0
			fps = (stat.values["framesPerSecond"] as? NSNumber)?.doubleValue ?? 0
			bytesSent = (stat.values["bytesSent"] as? NSNumber)?.intValue ?? 0
			limitation = (stat.values["qualityLimitationReason"] as? String) ?? "none"
		}
		if let codecId, let codecStat = report.statistics[codecId],
			let mime = codecStat.values["mimeType"] as? String
		{
			codec = mime.replacingOccurrences(of: "video/", with: "")
		}
	}
}

extension Array {
	fileprivate mutating func splice() -> [Element] {
		defer { removeAll() }
		return self
	}
}
