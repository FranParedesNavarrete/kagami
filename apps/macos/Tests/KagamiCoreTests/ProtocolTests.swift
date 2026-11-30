import Foundation
import Testing

@testable import KagamiCore

// Los literales JSON son lo que aceptan/emiten los esquemas zod de
// packages/shared/src/schemas.ts.

private func json(_ text: String) throws -> [String: Any] {
	try #require(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
}

@Suite struct ClientEncodingTests {
	@Test func joinRoom() throws {
		#expect(try ProtocolCodec.encode(.joinRoom(code: "AC3D")) == #"{"code":"AC3D","type":"join-room"}"#)
	}

	@Test func offerCarriesNestedSdp() throws {
		let text = try ProtocolCodec.encode(.offer(.init(type: .offer, sdp: "v=0\r\n")))
		#expect(text == #"{"sdp":{"sdp":"v=0\r\n","type":"offer"},"type":"offer"}"#)
	}

	@Test func iceOmitsNilOptionals() throws {
		let text = try ProtocolCodec.encode(.ice(.init(candidate: "candidate:1 1 udp 1 1.2.3.4 5 typ host")))
		let object = try json(text)
		let candidate = try #require(object["candidate"] as? [String: Any])
		#expect(object["type"] as? String == "ice")
		#expect(candidate.keys.sorted() == ["candidate"])
	}

	@Test func iceWithAllFields() throws {
		let text = try ProtocolCodec.encode(
			.ice(.init(candidate: "c", sdpMid: "0", sdpMLineIndex: 1, usernameFragment: "u")))
		let candidate = try #require(json(text)["candidate"] as? [String: Any])
		#expect(candidate["sdpMid"] as? String == "0")
		#expect(candidate["sdpMLineIndex"] as? Int == 1)
		#expect(candidate["usernameFragment"] as? String == "u")
	}

	@Test func bareMessages() throws {
		#expect(try ProtocolCodec.encode(.leave) == #"{"type":"leave"}"#)
		#expect(try ProtocolCodec.encode(.restartIce) == #"{"type":"restart-ice"}"#)
		#expect(try ProtocolCodec.encode(.createRoom) == #"{"type":"create-room"}"#)
	}

	@Test func aspectModeWireValues() throws {
		#expect(try ProtocolCodec.encode(.setAspectMode(.ratio16x9)) == #"{"mode":"16:9","type":"set-aspect-mode"}"#)
		#expect(try ProtocolCodec.encode(.setAspectMode(.expanded)) == #"{"mode":"expanded","type":"set-aspect-mode"}"#)
	}

	@Test func castStatusKeepsNullKeys() throws {
		let status = CastStatus(
			currentTimeSec: 1.5, durationSec: nil, paused: false, ended: false, volume: 0.5, errorMessage: nil)
		let object = try json(ProtocolCodec.encode(.castStatus(status)))
		#expect(object["type"] as? String == "cast-status")
		#expect(object["durationSec"] is NSNull)
		#expect(object["errorMessage"] is NSNull)
		#expect(object["volume"] as? Double == 0.5)
	}

	@Test func castMessages() throws {
		#expect(try ProtocolCodec.encode(.castSeek(positionSec: 12)) == #"{"positionSec":12,"type":"cast-seek"}"#)
		#expect(try ProtocolCodec.encode(.castUrl("https://a/b.mp4")) == #"{"type":"cast-url","url":"https://a/b.mp4"}"#)
	}
}

@Suite struct ServerDecodingTests {
	@Test func simpleMessages() throws {
		#expect(try ProtocolCodec.decode(#"{"type":"room-joined"}"#) == .roomJoined(resumeToken: nil))
		#expect(try ProtocolCodec.decode(#"{"type":"peer-left"}"#) == .peerLeft)
		#expect(try ProtocolCodec.decode(#"{"type":"restart-ice"}"#) == .restartIce)
		#expect(try ProtocolCodec.decode(#"{"type":"screen-alone-expired"}"#) == .screenAloneExpired)
	}

	@Test func answerAndIce() throws {
		let answer = try ProtocolCodec.decode(#"{"type":"answer","sdp":{"type":"answer","sdp":"x"}}"#)
		#expect(answer == .answer(.init(type: .answer, sdp: "x")))
		let ice = try ProtocolCodec.decode(
			#"{"type":"ice","candidate":{"candidate":"c","sdpMid":null,"sdpMLineIndex":0}}"#)
		#expect(ice == .ice(.init(candidate: "c", sdpMid: nil, sdpMLineIndex: 0)))
	}

	@Test func errorCodes() throws {
		for code in ["room-not-found", "room-expired", "room-full", "invalid-message"] {
			let message = try ProtocolCodec.decode(#"{"type":"error","code":"\#(code)","message":"m"}"#)
			guard case .error(let parsed, "m") = message else {
				Issue.record("not an error: \(message)")
				continue
			}
			#expect(parsed.rawValue == code)
		}
	}

	@Test func castResumedAndStatus() throws {
		#expect(try ProtocolCodec.decode(#"{"type":"cast-resumed","label":"film.mp4"}"#) == .castResumed(label: "film.mp4"))
		let status = try ProtocolCodec.decode(
			#"{"type":"cast-status","currentTimeSec":3,"durationSec":null,"paused":true,"ended":false,"volume":1,"errorMessage":null}"#
		)
		#expect(
			status
				== .castStatus(
					.init(currentTimeSec: 3, durationSec: nil, paused: true, ended: false, volume: 1, errorMessage: nil)))
	}

	@Test func castFileReady() throws {
		let message = try ProtocolCodec.decode(
			#"{"type":"cast-file-ready","path":"/cast/x","filename":"x.mp4","seekMayNotWork":false}"#)
		#expect(message == .castFileReady(path: "/cast/x", filename: "x.mp4", seekMayNotWork: false))
	}

	@Test func unknownTypeIsTolerated() throws {
		#expect(try ProtocolCodec.decode(#"{"type":"something-new","x":1}"#) == .unknown(type: "something-new"))
	}

	@Test func knownTypeWithBadBodyThrows() {
		#expect(throws: (any Error).self) { try ProtocolCodec.decode(#"{"type":"error","code":"nope","message":"m"}"#) }
		#expect(throws: (any Error).self) { try ProtocolCodec.decode("not json") }
	}
}

@Suite struct ResumeProtocolTests {
	private let token = "0123456789abcdef0123456789abcdef"

	@Test func clientMessages() throws {
		#expect(
			try ProtocolCodec.encode(.resumeRoom(code: "AC3D", token: token))
				== #"{"code":"AC3D","token":"\#(token)","type":"resume-room"}"#)
		#expect(try ProtocolCodec.encode(.ping) == #"{"type":"ping"}"#)
		#expect(try ProtocolCodec.encode(.setJitterTarget(ms: 400)) == #"{"ms":400,"type":"set-jitter-target"}"#)
		#expect(try ProtocolCodec.encode(.setJitterTarget(ms: 0)) == #"{"ms":0,"type":"set-jitter-target"}"#)
	}

	@Test func tokensOnRoomMessages() throws {
		#expect(
			try ProtocolCodec.decode(#"{"type":"room-joined","resumeToken":"\#(token)"}"#)
				== .roomJoined(resumeToken: token))
		#expect(
			try ProtocolCodec.decode(#"{"type":"room-created","code":"AC3D","expiresInMs":600000,"resumeToken":"\#(token)"}"#)
				== .roomCreated(code: "AC3D", expiresInMs: 600_000, resumeToken: token))
		// Server antiguo: sin token.
		#expect(
			try ProtocolCodec.decode(#"{"type":"room-created","code":"AC3D","expiresInMs":600000}"#)
				== .roomCreated(code: "AC3D", expiresInMs: 600_000, resumeToken: nil))
	}

	@Test func serverMessages() throws {
		#expect(
			try ProtocolCodec.decode(#"{"type":"room-resumed","role":"sender","paired":true,"expiresInMs":null}"#)
				== .roomResumed(role: .sender, paired: true, expiresInMs: nil))
		#expect(
			try ProtocolCodec.decode(#"{"type":"room-resumed","role":"screen","paired":false,"expiresInMs":1234}"#)
				== .roomResumed(role: .screen, paired: false, expiresInMs: 1234))
		#expect(
			try ProtocolCodec.decode(#"{"type":"peer-disconnected","graceMs":60000}"#) == .peerDisconnected(graceMs: 60000))
		#expect(try ProtocolCodec.decode(#"{"type":"peer-resumed"}"#) == .peerResumed)
		#expect(try ProtocolCodec.decode(#"{"type":"pong"}"#) == .pong)
		#expect(try ProtocolCodec.decode(#"{"type":"set-jitter-target","ms":400}"#) == .setJitterTarget(ms: 400))
	}

	@Test func invalidBodiesThrow() {
		#expect(throws: (any Error).self) { try ProtocolCodec.decode(#"{"type":"room-resumed","role":"x","paired":true,"expiresInMs":null}"#) }
		#expect(throws: (any Error).self) { try ProtocolCodec.decode(#"{"type":"peer-disconnected"}"#) }
	}
}

@Suite struct RoomCodeTests {
	@Test func alphabetMatchesSchema() {
		#expect(RoomCode.alphabet == "234679ACDEFGHJKMNPQRTUVWXYZ")
		#expect(RoomCode.length == 4)
	}

	@Test func validation() {
		#expect(RoomCode.isValid("AC3D"))
		#expect(RoomCode.isValid("2346"))
		#expect(!RoomCode.isValid("ac3d"))  // minusculas: se normalizan antes
		#expect(!RoomCode.isValid("AC3"))
		#expect(!RoomCode.isValid("AC3DE"))
		for ambiguous in ["O", "0", "I", "1", "L", "S", "5", "B", "8"] {
			#expect(!RoomCode.isValid("AC3" + ambiguous), "\(ambiguous) no esta en el alfabeto")
		}
	}

	@Test func normalizeUppercasesAndFilters() {
		#expect(RoomCode.normalize("ac3d") == "AC3D")
		#expect(RoomCode.normalize(" a-c 3 d ") == "AC3D")
		#expect(RoomCode.normalize("acdefghj") == "ACDE") 
		#expect(RoomCode.normalize("0o1l") == "")
	}
}
