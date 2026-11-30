import KagamiCore
import KagamiMedia

// Etiquetas de UI: las claves son el texto en ingles y se traducen con
// Resources/*.lproj/Localizable.strings.

extension CaptureMode {
	var label: String {
		switch self {
		case .movie: String(localized: "Movie")
		case .desktop: String(localized: "Desktop")
		}
	}
}

extension ResolutionPreset {
	var label: String {
		switch self {
		case .p720: "720p"
		case .p1080: "1080p"
		case .nativeCapped: String(localized: "Native (up to 1440p)")
		}
	}
}

extension VideoCodecChoice {
	var label: String {
		switch self {
		case .h264: String(localized: "H.264 (hardware)")
		case .vp8: String(localized: "VP8 (software)")
		}
	}
}

extension BitrateCeiling {
	func label(for mode: CaptureMode) -> String {
		switch self {
		case .automatic:
			let mbps = Double(mode.defaultBitrate) / 1_000_000
			return String(localized: "Automatic (\(mbps.formatted()) Mbps)")
		case .mbps2_5: return "2.5 Mbps"
		case .mbps5: return "5 Mbps"
		case .mbps8: return "8 Mbps"
		case .mbps12: return "12 Mbps"
		}
	}
}

enum StatusText {
	static func line(for phase: SessionPhase) -> String {
		switch phase {
		case .idle: return String(localized: "Not connected")
		case .connecting(let code): return String(localized: "Connecting to room \(code)…")
		case .negotiating(let code): return String(localized: "Starting stream to room \(code)…")
		case .sharing(let code): return String(localized: "Sharing to room \(code)")
		case .paused(let code): return String(localized: "Paused · room \(code)")
		case .reconnecting(let code, _): return String(localized: "Reconnecting to the server… · room \(code)")
		case .peerAway(let code, _): return String(localized: "TV reconnecting… · room \(code)")
		case .ended(.userStopped): return String(localized: "Sharing stopped")
		case .ended(.tvLeft): return String(localized: "The TV closed the room")
		case .ended(.connectionLost): return String(localized: "Connection to the server was lost")
		case .failed(let failure): return message(for: failure)
		}
	}

	static func message(for failure: SessionFailure) -> String {
		switch failure {
		case .roomNotFound: String(localized: "Room not found. Check the code on the TV.")
		case .roomExpired: String(localized: "That code has expired. Use the new one on the TV.")
		case .roomFull: String(localized: "That room already has a sender.")
		case .serverUnreachable: String(localized: "Can't reach the kagami server. Check Settings.")
		case .serverRejected(let text): String(localized: "The server rejected the request: \(text)")
		case .media(let text): String(localized: "Streaming failed: \(text)")
		case .permissionDenied:
			String(localized: "Screen Recording permission is required. Allow kagami in System Settings, then reopen it.")
		case .invalidServerURL: String(localized: "The server address is not valid. Check Settings.")
		}
	}

	static func notice(_ notice: SenderSession.Notice) -> String {
		switch notice {
		case .virtualDisplayUnavailable:
			String(localized: "The virtual screen is not supported on this Mac.")
		case .virtualDisplayFailed(let text): String(localized: "Could not create the virtual screen: \(text)")
		case .shareFailed(let text): String(localized: "Could not switch what is shared: \(text)")
		}
	}
}
