import Testing

@testable import KagamiCore

@Suite struct StateMachineTests {
	private func run(_ events: [SessionEvent], from start: SessionPhase = .idle) -> SessionPhase {
		events.reduce(start, SessionStateMachine.reduce)
	}

	@Test func happyPath() {
		#expect(run([.connectRequested(code: "AC3D")]) == .connecting(code: "AC3D"))
		#expect(run([.connectRequested(code: "AC3D"), .roomJoined]) == .negotiating(code: "AC3D"))
		#expect(run([.connectRequested(code: "AC3D"), .roomJoined, .mediaConnected]) == .sharing(code: "AC3D"))
	}

	@Test func invalidCodeIsIgnored() {
		#expect(run([.connectRequested(code: "ab")]) == .idle)
		#expect(run([.connectRequested(code: "AB1D")]) == .idle)
	}

	@Test func pauseAndResume() {
		let sharing: SessionPhase = .sharing(code: "AC3D")
		#expect(run([.pauseRequested], from: sharing) == .paused(code: "AC3D"))
		#expect(run([.pauseRequested, .resumeRequested], from: sharing) == sharing)
		// No se puede pausar sin estar compartiendo.
		#expect(run([.pauseRequested], from: .connecting(code: "AC3D")) == .connecting(code: "AC3D"))
	}

	@Test func restartIceReturnsToNegotiating() {
		#expect(run([.mediaDisconnected], from: .sharing(code: "AC3D")) == .negotiating(code: "AC3D"))
		#expect(run([.mediaDisconnected, .mediaConnected], from: .sharing(code: "AC3D")) == .sharing(code: "AC3D"))
	}

	@Test func stopFromAnyActivePhase() {
		for phase: SessionPhase in [
			.connecting(code: "AC3D"), .negotiating(code: "AC3D"), .sharing(code: "AC3D"), .paused(code: "AC3D"),
		] {
			#expect(run([.stopRequested], from: phase) == .ended(.userStopped))
		}
		#expect(run([.stopRequested], from: .idle) == .idle)
	}

	@Test func tvLeaving() {
		#expect(run([.peerLeft], from: .sharing(code: "AC3D")) == .ended(.tvLeft))
	}

	@Test func serverErrors() {
		let connecting: SessionPhase = .connecting(code: "AC3D")
		#expect(run([.serverError(.roomNotFound, message: "")], from: connecting) == .failed(.roomNotFound))
		#expect(run([.serverError(.roomExpired, message: "")], from: connecting) == .failed(.roomExpired))
		#expect(run([.serverError(.roomFull, message: "")], from: connecting) == .failed(.roomFull))
		#expect(run([.serverError(.invalidMessage, message: "x")], from: connecting) == .failed(.serverRejected("x")))
	}

	@Test func socketLoss() {
		#expect(run([.socketUnreachable], from: .connecting(code: "AC3D")) == .failed(.serverUnreachable))
		#expect(run([.socketClosed], from: .sharing(code: "AC3D")) == .ended(.connectionLost))
		#expect(run([.socketClosed], from: .idle) == .idle)
	}

	@Test func canReconnectAfterTerminalStates() {
		#expect(run([.connectRequested(code: "AC3D")], from: .ended(.tvLeft)) == .connecting(code: "AC3D"))
		#expect(run([.connectRequested(code: "AC3D")], from: .failed(.roomNotFound)) == .connecting(code: "AC3D"))
		// Con sesion viva no se admite otro connect.
		#expect(run([.connectRequested(code: "2346")], from: .sharing(code: "AC3D")) == .sharing(code: "AC3D"))
	}

	@Test func permissionDenied() {
		#expect(run([.permissionDenied]) == .failed(.permissionDenied))
	}

	@Test func mediaFailure() {
		#expect(run([.mediaFailed("boom")], from: .negotiating(code: "AC3D")) == .failed(.media("boom")))
	}
}

@Suite struct ResumeStateTests {
	private func run(_ events: [SessionEvent], from start: SessionPhase) -> SessionPhase {
		events.reduce(start, SessionStateMachine.reduce)
	}

	@Test func signalingLossAndResume() {
		let sharing: SessionPhase = .sharing(code: "AC3D")
		#expect(run([.signalingLost], from: sharing) == .reconnecting(code: "AC3D", paused: false))
		#expect(run([.signalingLost, .signalingResumed], from: sharing) == .negotiating(code: "AC3D"))
		// ICE vuelve a conectar tras el restart y la sesion sigue compartiendo.
		#expect(run([.signalingLost, .signalingResumed, .mediaConnected], from: sharing) == sharing)
	}

	@Test func pausedSurvivesReconnect() {
		let paused: SessionPhase = .paused(code: "AC3D")
		#expect(run([.signalingLost], from: paused) == .reconnecting(code: "AC3D", paused: true))
		#expect(run([.signalingLost, .signalingResumed], from: paused) == paused)
	}

	@Test func resumeFailureEndsSession() {
		let sharing: SessionPhase = .sharing(code: "AC3D")
		#expect(run([.signalingLost, .resumeFailed], from: sharing) == .ended(.connectionLost))
		#expect(run([.resumeFailed], from: sharing) == sharing)  // sin reconexion en curso no hay nada que fallar
	}

	@Test func tvReconnecting() {
		let sharing: SessionPhase = .sharing(code: "AC3D")
		#expect(run([.peerDisconnected], from: sharing) == .peerAway(code: "AC3D", paused: false))
		#expect(run([.peerDisconnected, .peerResumed], from: sharing) == sharing)
		#expect(run([.peerDisconnected, .peerResumed], from: .paused(code: "AC3D")) == .paused(code: "AC3D"))
		// El corte de nuestro lado gana y recuerda el estado.
		#expect(
			run([.peerDisconnected, .signalingLost], from: sharing) == .reconnecting(code: "AC3D", paused: false))
	}

	@Test func terminalEventsStillWorkWhileReconnecting() {
		let reconnecting: SessionPhase = .reconnecting(code: "AC3D", paused: false)
		#expect(run([.stopRequested], from: reconnecting) == .ended(.userStopped))
		#expect(run([.peerLeft], from: reconnecting) == .ended(.tvLeft))
		#expect(reconnecting.isActive)
		#expect(run([.peerLeft], from: .peerAway(code: "AC3D", paused: false)) == .ended(.tvLeft))
	}

	@Test func connectIgnoredWhileReconnecting() {
		let reconnecting: SessionPhase = .reconnecting(code: "AC3D", paused: false)
		#expect(run([.connectRequested(code: "2346")], from: reconnecting) == reconnecting)
	}
}

@Suite struct BackoffTests {
	@Test func exponentialWithCap() {
		let policy = BackoffPolicy(baseDelay: 0.5, maxDelay: 4, maxAttempts: 6)
		#expect(policy.delay(beforeAttempt: 0) == 0)
		#expect(policy.delay(beforeAttempt: 1) == 0.5)
		#expect(policy.delay(beforeAttempt: 2) == 1)
		#expect(policy.delay(beforeAttempt: 3) == 2)
		#expect(policy.delay(beforeAttempt: 4) == 4)
		#expect(policy.delay(beforeAttempt: 5) == 4)
	}
}
