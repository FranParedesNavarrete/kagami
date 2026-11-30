import Foundation
import KagamiCore

// Humo de interoperabilidad con el server REAL: une una sala, envia una
// oferta y un ice, y espera la respuesta de la "pantalla" (otro cliente).
//   kagami-smoke <ws-url> <code>                  camino feliz
//   kagami-smoke <ws-url> <code> --expect-error   debe recibir room-not-found

func fail(_ message: String) -> Never {
	FileHandle.standardError.write(Data("FAIL: \(message)\n".utf8))
	exit(1)
}

// Vigilante global: si algo se queda esperando, el humo falla en vez de colgarse.
DispatchQueue.global().asyncAfter(deadline: .now() + 15) { fail("timeout") }

let arguments = CommandLine.arguments
guard arguments.count >= 3, let url = URL(string: arguments[1]) else { fail("usage: kagami-smoke <ws-url> <code> [--expect-error]") }
let code = arguments[2]
let expectError = arguments.contains("--expect-error")
let expectResume = arguments.contains("--resume")


func run(url: URL, code: String, expectError: Bool, expectResume: Bool) async throws {
	let client = SignalingClient(url: url, backoff: BackoffPolicy(baseDelay: 0.2, maxDelay: 1, maxAttempts: 3))
	do { try await client.connect() } catch { fail("cannot connect: \(error)") }
	print("connected")
	try await client.send(.joinRoom(code: code))

	if expectError {
		for await event in client.events {
			if case .message(.error(let errorCode, _)) = event {
				guard errorCode == .roomNotFound else { fail("expected room-not-found, got \(errorCode)") }
				print("OK: room-not-found received for bogus code")
				await client.close()
				return
			}
		}
		fail("expected room-not-found")
	}

	var iterator = client.events.makeAsyncIterator()
	while let event = await iterator.next() {
		if case .message(.roomJoined) = event { break }
		if case .message(.error(let errorCode, _)) = event { fail("join failed: \(errorCode)") }
	}
	print("OK: room-joined")

	try await client.send(.offer(SessionDescription(type: .offer, sdp: "v=0\r\no=- 1 1 IN IP4 127.0.0.1\r\ns=smoke\r\nt=0 0\r\n")))
	try await client.send(
		.ice(ICECandidate(candidate: "candidate:1 1 udp 2122260223 192.168.1.2 54321 typ host", sdpMid: "0", sdpMLineIndex: 0)))

	var gotAnswer = false
	var gotIce = false
	let deadline = Date().addingTimeInterval(8)
	while !(gotAnswer && gotIce), Date() < deadline, let event = await iterator.next() {
		guard case .message(let message) = event else { continue }
		switch message {
		case .answer(let description) where description.type == .answer:
			gotAnswer = true
			print("OK: answer relayed (\(description.sdp.count) bytes)")
		case .ice(let candidate):
			gotIce = true
			print("OK: ice relayed (\(candidate.candidate))")
		default: break
		}
	}
	guard gotAnswer, gotIce else { fail("missing answer/ice (answer=\(gotAnswer) ice=\(gotIce))") }
	if expectResume {
		// Corte ANORMAL del socket del emisor (el mismo camino que una caida de
		// red): el server debe dejar la sala en gracia y aceptar el token.
		print("dropping the sender socket abnormally…")
		await client.simulateAbnormalDrop()
		var sawReconnecting = false
		var sawResumed = false
		for await event in client.events {
			switch event {
			case .reconnecting: sawReconnecting = true
			case .resumed: sawResumed = true
			case .message(let m): print("  event: \(m)")
			case .resumeFailed, .closed: fail("resume failed: \(event)")
			default: break
			}
			if sawResumed { break }
		}
		guard sawReconnecting, sawResumed else { fail("reconnecting=\(sawReconnecting) resumed=\(sawResumed)") }
		print("OK: reconnected and room-resumed")
		// La sala sigue viva y la tele sigue recibiendo: nueva oferta (ICE restart).
		try await client.send(.offer(SessionDescription(type: .offer, sdp: "v=0\r\ns=after-resume\r\n")))
		var answered = false
		while let event = await iterator.next() {
			if case .message(.answer) = event { answered = true; break }
		}
		guard answered else { fail("no answer after resume") }
		print("OK: offer/answer after resume")
	}
	try await client.send(.leave)
	await client.close()
	print("PASS")

}

try await run(url: url, code: code, expectError: expectError, expectResume: expectResume)
