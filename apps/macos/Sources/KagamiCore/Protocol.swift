import Foundation

// Espejo EXACTO de packages/shared/src/schemas.ts. Todo el protocolo vive
// en este unico fichero para poder resincronizarlo de una pasada cuando
// el esquema cambie. Los tipos de mensaje que este emisor aun no conoce
// no rompen la decodificacion: caen en `.unknown`.

// MARK: - Codigo de sala

public enum RoomCode {
	// Alfabeto sin ambiguas visuales (sin O/0, I/1/L, S/5, B/8).
	public static let alphabet = "234679ACDEFGHJKMNPQRTUVWXYZ"
	public static let length = 4

	/// Normaliza lo que teclea el usuario: mayusculas, sin espacios y solo
	/// caracteres del alfabeto, recortado a la longitud del codigo.
	public static func normalize(_ input: String) -> String {
		String(
			input.uppercased()
				.filter { alphabet.contains($0) }
				.prefix(length)
		)
	}

	public static func isValid(_ code: String) -> Bool {
		code.count == length && code.allSatisfy { alphabet.contains($0) }
	}
}

// MARK: - Piezas compartidas

public struct SessionDescription: Codable, Equatable, Sendable {
	public enum Kind: String, Codable, Sendable {
		case offer, answer, pranswer, rollback
	}

	public var type: Kind
	public var sdp: String

	public init(type: Kind, sdp: String) {
		self.type = type
		self.sdp = sdp
	}
}

public struct ICECandidate: Codable, Equatable, Sendable {
	public var candidate: String
	public var sdpMid: String?
	public var sdpMLineIndex: Int?
	public var usernameFragment: String?

	public init(
		candidate: String,
		sdpMid: String? = nil,
		sdpMLineIndex: Int? = nil,
		usernameFragment: String? = nil
	) {
		self.candidate = candidate
		self.sdpMid = sdpMid
		self.sdpMLineIndex = sdpMLineIndex
		self.usernameFragment = usernameFragment
	}

	// zod acepta ausente o null en los tres opcionales; se omiten si son nil.
	public func encode(to encoder: Encoder) throws {
		var container = encoder.container(keyedBy: CodingKeys.self)
		try container.encode(candidate, forKey: .candidate)
		try container.encodeIfPresent(sdpMid, forKey: .sdpMid)
		try container.encodeIfPresent(sdpMLineIndex, forKey: .sdpMLineIndex)
		try container.encodeIfPresent(usernameFragment, forKey: .usernameFragment)
	}
}

public enum AspectMode: String, Codable, Sendable, CaseIterable {
	case auto
	case expanded
	case ratio16x9 = "16:9"
	case ratio21x9 = "21:9"
	case ratio4x3 = "4:3"
}

public struct CastStatus: Codable, Equatable, Sendable {
	public var currentTimeSec: Double
	public var durationSec: Double?
	public var paused: Bool
	public var ended: Bool
	public var volume: Double
	public var errorMessage: String?

	public init(
		currentTimeSec: Double,
		durationSec: Double?,
		paused: Bool,
		ended: Bool,
		volume: Double,
		errorMessage: String?
	) {
		self.currentTimeSec = currentTimeSec
		self.durationSec = durationSec
		self.paused = paused
		self.ended = ended
		self.volume = volume
		self.errorMessage = errorMessage
	}

	// durationSec y errorMessage son `nullable` (sin optional) en zod: la
	// clave tiene que viajar siempre, con null si no hay valor.
	public func encode(to encoder: Encoder) throws {
		var container = encoder.container(keyedBy: CodingKeys.self)
		try container.encode(currentTimeSec, forKey: .currentTimeSec)
		try container.encode(durationSec, forKey: .durationSec)
		try container.encode(paused, forKey: .paused)
		try container.encode(ended, forKey: .ended)
		try container.encode(volume, forKey: .volume)
		try container.encode(errorMessage, forKey: .errorMessage)
	}
}

// MARK: - Cliente -> server

public enum ClientMessage: Equatable, Sendable {
	case createRoom
	case joinRoom(code: String)
	case offer(SessionDescription)
	case answer(SessionDescription)
	case ice(ICECandidate)
	case leave
	case restartIce
	case setAspectMode(AspectMode)
	case castUrl(String)
	case castPlay
	case castPause
	case castSeek(positionSec: Double)
	case castVolume(Double)
	case castStatus(CastStatus)
	// Aditivos de SPECS.md §6.1.
	case resumeRoom(code: String, token: String)
	case ping
	/// 0...4000 ms; el server lo relaya a la pantalla (modo pelicula).
	case setJitterTarget(ms: Int)
}

extension ClientMessage: Encodable {
	private enum Keys: String, CodingKey {
		case type, code, sdp, candidate, mode, url, positionSec, volume, token, ms
	}

	public func encode(to encoder: Encoder) throws {
		var c = encoder.container(keyedBy: Keys.self)
		switch self {
		case .createRoom: try c.encode("create-room", forKey: .type)
		case .joinRoom(let code):
			try c.encode("join-room", forKey: .type)
			try c.encode(code, forKey: .code)
		case .offer(let sdp):
			try c.encode("offer", forKey: .type)
			try c.encode(sdp, forKey: .sdp)
		case .answer(let sdp):
			try c.encode("answer", forKey: .type)
			try c.encode(sdp, forKey: .sdp)
		case .ice(let candidate):
			try c.encode("ice", forKey: .type)
			try c.encode(candidate, forKey: .candidate)
		case .leave: try c.encode("leave", forKey: .type)
		case .restartIce: try c.encode("restart-ice", forKey: .type)
		case .setAspectMode(let mode):
			try c.encode("set-aspect-mode", forKey: .type)
			try c.encode(mode, forKey: .mode)
		case .castUrl(let url):
			try c.encode("cast-url", forKey: .type)
			try c.encode(url, forKey: .url)
		case .castPlay: try c.encode("cast-play", forKey: .type)
		case .castPause: try c.encode("cast-pause", forKey: .type)
		case .castSeek(let positionSec):
			try c.encode("cast-seek", forKey: .type)
			try c.encode(positionSec, forKey: .positionSec)
		case .castVolume(let volume):
			try c.encode("cast-volume", forKey: .type)
			try c.encode(volume, forKey: .volume)
		case .castStatus(let status):
			try c.encode("cast-status", forKey: .type)
			try status.encode(to: encoder)
		case .resumeRoom(let code, let token):
			try c.encode("resume-room", forKey: .type)
			try c.encode(code, forKey: .code)
			try c.encode(token, forKey: .token)
		case .ping: try c.encode("ping", forKey: .type)
		case .setJitterTarget(let ms):
			try c.encode("set-jitter-target", forKey: .type)
			try c.encode(ms, forKey: .ms)
		}
	}
}

// MARK: - Server -> cliente

public enum ServerErrorCode: String, Codable, Sendable {
	case roomNotFound = "room-not-found"
	case roomExpired = "room-expired"
	case roomFull = "room-full"
	case invalidMessage = "invalid-message"
}

public enum ResumeRole: String, Codable, Sendable {
	case screen, sender
}

public enum ServerMessage: Equatable, Sendable {
	case roomCreated(code: String, expiresInMs: Double, resumeToken: String?)
	/// `resumeToken` lo emite el server (SPECS §6.1); un server antiguo no lo manda.
	case roomJoined(resumeToken: String?)
	case peerJoined
	case offer(SessionDescription)
	case answer(SessionDescription)
	case ice(ICECandidate)
	case peerLeft
	case restartIce
	case setAspectMode(AspectMode)
	case castUrl(String)
	case castPlay
	case castPause
	case castSeek(positionSec: Double)
	case castVolume(Double)
	case castStatus(CastStatus)
	case castFileProcessing(percent: Double?)
	case castFileReady(path: String, filename: String, seekMayNotWork: Bool)
	case castFileError(message: String)
	case castResumed(label: String)
	case screenAloneExpired
	case roomResumed(role: ResumeRole, paired: Bool, expiresInMs: Double?)
	case peerDisconnected(graceMs: Double)
	case peerResumed
	case pong
	case setJitterTarget(ms: Int)
	case error(code: ServerErrorCode, message: String)
	/// Tipo que este cliente no conoce (protocolo ampliado en el server).
	case unknown(type: String)
}

extension ServerMessage: Decodable {
	private enum Keys: String, CodingKey {
		case type, code, expiresInMs, sdp, candidate, mode, url, positionSec
		case volume, percent, path, filename, seekMayNotWork, message, label
		case resumeToken, role, paired, graceMs, ms
	}

	public init(from decoder: Decoder) throws {
		let c = try decoder.container(keyedBy: Keys.self)
		let type = try c.decode(String.self, forKey: .type)
		switch type {
		case "room-created":
			self = .roomCreated(
				code: try c.decode(String.self, forKey: .code),
				expiresInMs: try c.decode(Double.self, forKey: .expiresInMs),
				resumeToken: try c.decodeIfPresent(String.self, forKey: .resumeToken)
			)
		case "room-joined":
			self = .roomJoined(resumeToken: try c.decodeIfPresent(String.self, forKey: .resumeToken))
		case "peer-joined": self = .peerJoined
		case "offer": self = .offer(try c.decode(SessionDescription.self, forKey: .sdp))
		case "answer": self = .answer(try c.decode(SessionDescription.self, forKey: .sdp))
		case "ice": self = .ice(try c.decode(ICECandidate.self, forKey: .candidate))
		case "peer-left": self = .peerLeft
		case "restart-ice": self = .restartIce
		case "set-aspect-mode":
			self = .setAspectMode(try c.decode(AspectMode.self, forKey: .mode))
		case "cast-url": self = .castUrl(try c.decode(String.self, forKey: .url))
		case "cast-play": self = .castPlay
		case "cast-pause": self = .castPause
		case "cast-seek":
			self = .castSeek(positionSec: try c.decode(Double.self, forKey: .positionSec))
		case "cast-volume": self = .castVolume(try c.decode(Double.self, forKey: .volume))
		case "cast-status": self = .castStatus(try CastStatus(from: decoder))
		case "cast-file-processing":
			self = .castFileProcessing(percent: try c.decodeIfPresent(Double.self, forKey: .percent))
		case "cast-file-ready":
			self = .castFileReady(
				path: try c.decode(String.self, forKey: .path),
				filename: try c.decode(String.self, forKey: .filename),
				seekMayNotWork: try c.decode(Bool.self, forKey: .seekMayNotWork)
			)
		case "cast-file-error":
			self = .castFileError(message: try c.decode(String.self, forKey: .message))
		case "cast-resumed": self = .castResumed(label: try c.decode(String.self, forKey: .label))
		case "screen-alone-expired": self = .screenAloneExpired
		case "room-resumed":
			self = .roomResumed(
				role: try c.decode(ResumeRole.self, forKey: .role),
				paired: try c.decode(Bool.self, forKey: .paired),
				expiresInMs: try c.decodeIfPresent(Double.self, forKey: .expiresInMs)
			)
		case "peer-disconnected":
			self = .peerDisconnected(graceMs: try c.decode(Double.self, forKey: .graceMs))
		case "peer-resumed": self = .peerResumed
		case "pong": self = .pong
		case "set-jitter-target":
			self = .setJitterTarget(ms: try c.decode(Int.self, forKey: .ms))
		case "error":
			self = .error(
				code: try c.decode(ServerErrorCode.self, forKey: .code),
				message: try c.decode(String.self, forKey: .message)
			)
		default: self = .unknown(type: type)
		}
	}
}

// MARK: - Codec JSON

public enum ProtocolCodec {
	public static func encode(_ message: ClientMessage) throws -> String {
		let encoder = JSONEncoder()
		encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
		return String(decoding: try encoder.encode(message), as: UTF8.self)
	}

	public static func decode(_ text: String) throws -> ServerMessage {
		try JSONDecoder().decode(ServerMessage.self, from: Data(text.utf8))
	}
}
