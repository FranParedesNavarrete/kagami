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

extension AspectMode {
	var label: String {
		switch self {
		case .auto: String(localized: "Auto")
		case .expanded: String(localized: "Expanded")
		case .ratio16x9: "16:9"
		case .ratio4x3: "4:3"
		case .ratio21x9: "21:9"
		}
	}

	/// Orden del menu (el de `ASPECT_MODES` del web, con 4:3 antes que 21:9).
	static let menuOrder: [AspectMode] = [.auto, .expanded, .ratio16x9, .ratio4x3, .ratio21x9]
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
		case .applying(let code): return String(localized: "Applying new settings… · room \(code)")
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
		case .audioDeviceMissing(let name): String(localized: "Audio input “\(name)” is not connected.")
		case .microphoneDenied:
			String(localized: "Microphone access is needed to read an audio input. Allow kagami in System Settings.")
		case .audioInputFailed(let text): String(localized: "Could not start the audio input: \(text)")
		case .audioMuteFailed(let text):
			String(localized: "Could not mute this Mac: \(text) Sharing without muting.")
		case .audioMuteDenied:
			String(
				localized:
					"Muting needs System Audio Recording access. Allow kagami in System Settings, then turn it on again. Sharing without muting."
			)
		}
	}
}

enum UpdateText {
	static func status(state: AppUpdater.State, available: AvailableUpdate?) -> String {
		switch state {
		case .checking: return String(localized: "Checking for updates…")
		case .downloading(let fraction): return String(localized: "Downloading update… \(Int(fraction * 100))%")
		case .verifying: return String(localized: "Verifying update…")
		case .installing: return String(localized: "Restarting to finish the update…")
		case .failed(let failure): return Self.failure(failure)
		case .idle, .upToDate:
			if let available { return String(localized: "Version \(available.version.description) is available") }
			return state == .upToDate ? String(localized: "kagami is up to date") : ""
		}
	}

	static func failure(_ failure: UpdateFailure) -> String {
		switch failure {
		case .checkFailed: String(localized: "Couldn't check for updates.")
		case .downloadFailed: String(localized: "Couldn't download the update.")
		case .checksumMismatch:
			String(localized: "The downloaded update is corrupted (checksum mismatch). Nothing was installed.")
		case .mountFailed: String(localized: "Couldn't open the downloaded update.")
		case .verificationFailed(let detail):
			String(localized: "The update was rejected because it could not be verified as this app's own signature. Nothing was installed. (\(detail))")
		case .notWritable(let folder):
			String(localized: "kagami can't replace itself in \(folder). Install the update manually from the releases page.")
		case .installFailed(let detail): String(localized: "Couldn't install the update: \(detail)")
		}
	}
}
