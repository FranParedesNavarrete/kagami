import Testing

@testable import KagamiCore

@Suite struct RenegotiationTests {
	private func run(_ events: [SessionEvent], from start: SessionPhase) -> SessionPhase {
		events.reduce(start, SessionStateMachine.reduce)
	}

	private let sharing: SessionPhase = .sharing(code: "AC3D")

	@Test func resolutionChangeGoesThroughApplyingToNegotiatingToSharing() {
		#expect(run([.reconfigureRequested], from: sharing) == .applying(code: "AC3D"))
		#expect(run([.reconfigureRequested, .reconfigured], from: sharing) == .negotiating(code: "AC3D"))
		#expect(run([.reconfigureRequested, .reconfigured, .mediaConnected], from: sharing) == sharing)
	}

	@Test func iceMayConnectBeforeTheReconfiguredEventIsRecorded() {
		#expect(run([.reconfigureRequested, .mediaConnected], from: sharing) == sharing)
		// Y el `reconfigured` tardio no empeora nada.
		#expect(run([.reconfigureRequested, .mediaConnected, .reconfigured], from: sharing) == sharing)
	}

	@Test func onlySharingCanBeReconfigured() {
		for phase: SessionPhase in [
			.idle, .connecting(code: "AC3D"), .negotiating(code: "AC3D"), .paused(code: "AC3D"),
			.reconnecting(code: "AC3D", paused: false),
		] {
			#expect(run([.reconfigureRequested], from: phase) == phase)
		}
	}

	@Test func applyingIsAnActiveSessionAndCanBeStopped() {
		let applying: SessionPhase = .applying(code: "AC3D")
		#expect(applying.isActive)
		#expect(applying.code == "AC3D")
		#expect(run([.stopRequested], from: applying) == .ended(.userStopped))
		#expect(run([.peerLeft], from: applying) == .ended(.tvLeft))
		#expect(run([.mediaFailed("boom")], from: applying) == .failed(.media("boom")))
	}

	@Test func signalingLossWhileApplyingResumesIntoNegotiating() {
		let lost = run([.signalingLost], from: .applying(code: "AC3D"))
		#expect(lost == .reconnecting(code: "AC3D", paused: false))
		#expect(run([.signalingResumed], from: lost) == .negotiating(code: "AC3D"))
	}
}
