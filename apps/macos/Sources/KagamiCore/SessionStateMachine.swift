import Foundation

public enum SessionEndReason: Equatable, Sendable {
	case userStopped
	/// La tele cerro la sala (peer-left): el codigo ya no vale.
	case tvLeft
	/// El WebSocket se cayo a mitad de sesion. El server mata la sala cuando
	/// el emisor se va, asi que reconectar no recupera nada.
	case connectionLost
}

public enum SessionFailure: Equatable, Sendable {
	case roomNotFound
	case roomExpired
	case roomFull
	case serverUnreachable
	case serverRejected(String)
	case media(String)
	case permissionDenied
	case invalidServerURL
}

public enum SessionPhase: Equatable, Sendable {
	case idle
	/// Abriendo el WebSocket y esperando `room-joined`.
	case connecting(code: String)
	/// Unido a la sala; oferta enviada, esperando que ICE conecte.
	case negotiating(code: String)
	case sharing(code: String)
	case paused(code: String)
	/// Se perdio el WebSocket con el server y se intenta reanudar la sala
	/// (SPECS §6.1); el video P2P puede seguir vivo. `paused` recuerda si el
	/// usuario habia pausado.
	case reconnecting(code: String, paused: Bool)
	/// La tele perdio su señalizacion y esta en ventana de gracia.
	case peerAway(code: String, paused: Bool)
	case ended(SessionEndReason)
	case failed(SessionFailure)

	public var code: String? {
		switch self {
		case .connecting(let code), .negotiating(let code), .sharing(let code), .paused(let code),
			.reconnecting(let code, _), .peerAway(let code, _): code
		default: nil
		}
	}

	/// Hay una sesion viva que hay que cerrar para empezar otra.
	public var isActive: Bool { code != nil }
}

public enum SessionEvent: Equatable, Sendable {
	case connectRequested(code: String)
	case roomJoined
	case mediaConnected
	case mediaDisconnected
	case pauseRequested
	case resumeRequested
	case signalingLost
	case signalingResumed
	case resumeFailed
	case peerDisconnected
	case peerResumed
	case peerLeft
	case serverError(ServerErrorCode, message: String)
	case socketUnreachable
	case socketClosed
	case mediaFailed(String)
	case permissionDenied
	case invalidServerURL
	case stopRequested
}

// Reductor puro: sin I/O, para poder probar todas las transiciones.
public enum SessionStateMachine {
	public static func reduce(_ phase: SessionPhase, _ event: SessionEvent) -> SessionPhase {
		switch (phase, event) {
		case (.idle, .connectRequested(let code)),
			(.ended, .connectRequested(let code)),
			(.failed, .connectRequested(let code)):
			guard RoomCode.isValid(code) else { return phase }
			return .connecting(code: code)

		case (.connecting(let code), .roomJoined):
			return .negotiating(code: code)

		case (.negotiating(let code), .mediaConnected):
			return .sharing(code: code)
		// Un restart-ice pone la sesion otra vez a negociar.
		case (.sharing(let code), .mediaDisconnected), (.paused(let code), .mediaDisconnected):
			return .negotiating(code: code)

		case (.sharing(let code), .pauseRequested):
			return .paused(code: code)
		case (.paused(let code), .resumeRequested):
			return .sharing(code: code)

		case (.sharing(let code), .signalingLost), (.negotiating(let code), .signalingLost),
			(.peerAway(let code, false), .signalingLost):
			return .reconnecting(code: code, paused: false)
		case (.paused(let code), .signalingLost), (.peerAway(let code, true), .signalingLost):
			return .reconnecting(code: code, paused: true)
		case (.reconnecting(let code, let paused), .signalingResumed):
			return paused ? .paused(code: code) : .negotiating(code: code)
		case (.reconnecting, .resumeFailed):
			return .ended(.connectionLost)

		case (.sharing(let code), .peerDisconnected):
			return .peerAway(code: code, paused: false)
		case (.paused(let code), .peerDisconnected):
			return .peerAway(code: code, paused: true)
		case (.peerAway(let code, let paused), .peerResumed):
			return paused ? .paused(code: code) : .sharing(code: code)

		case (_, .stopRequested) where phase.isActive:
			return .ended(.userStopped)

		case (_, .peerLeft) where phase.isActive:
			return .ended(.tvLeft)

		case (_, .serverError(let code, let message)) where phase.isActive:
			switch code {
			case .roomNotFound: return .failed(.roomNotFound)
			case .roomExpired: return .failed(.roomExpired)
			case .roomFull: return .failed(.roomFull)
			case .invalidMessage: return .failed(.serverRejected(message))
			}

		case (.connecting, .socketUnreachable):
			return .failed(.serverUnreachable)
		case (_, .socketUnreachable) where phase.isActive, (_, .socketClosed) where phase.isActive:
			return .ended(.connectionLost)

		case (_, .mediaFailed(let reason)) where phase.isActive:
			return .failed(.media(reason))

		case (_, .permissionDenied):
			return .failed(.permissionDenied)

		case (_, .invalidServerURL):
			return .failed(.invalidServerURL)

		default:
			return phase
		}
	}
}
