import AppKit
import KagamiCore
import KagamiMedia
import SwiftUI

struct MenuContent: View {
	@Bindable var session: SenderSession
	@Environment(\.openWindow) private var openWindow
	@AppStorage(AppSettings.serverURLKey) private var serverURL = ""

	var body: some View {
		Text(verbatim: StatusText.line(for: session.phase))
		if case .sharing = session.phase, session.stats.width > 0 {
			Text(verbatim: session.stats.summary)
		}
		if let notice = session.notice {
			Text(verbatim: StatusText.notice(notice))
		}
		if case .failed(.permissionDenied) = session.phase {
			Button("Open Screen Recording settings…") { openScreenRecordingSettings() }
		}

		Divider()
		sessionControls

		Divider()
		shareMenu
		qualityMenu
		Toggle("Include system audio", isOn: $session.settings.includeSystemAudio)

		Divider()
		Button("Open kagami in browser") {
			if let url = ServerEndpoint.webURL(from: serverURL) {
				NSWorkspace.shared.open(url)
			} else {
				open(WindowID.settings)
			}
		}
		Button("Settings…") { open(WindowID.settings) }
			.keyboardShortcut(",")
		Button("Quit kagami") { NSApplication.shared.terminate(nil) }
			.keyboardShortcut("q")
	}

	@ViewBuilder
	private var sessionControls: some View {
		switch session.phase {
		case .connecting, .negotiating:
			Button("Cancel") { session.stop() }
		case .reconnecting, .peerAway:
			Button("Stop sharing") { session.stop() }
		case .sharing:
			Button("Pause sharing") { session.pause() }
			Button("Stop sharing") { session.stop() }
		case .paused:
			Button("Resume sharing") { session.resume() }
			Button("Stop sharing") { session.stop() }
		default:
			Button("Connect to TV…") { open(WindowID.connect) }
				.keyboardShortcut("k")
		}
	}

	private var shareMenu: some View {
		Menu("Share") {
			Picker("Display", selection: shareSelection) {
				ForEach(session.physicalDisplays) { display in
					Text(verbatim: "\(display.name) (\(display.pixelWidth)×\(display.pixelHeight))")
						.tag(ShareSource.display(display.id))
				}
				if session.isExtraScreenOn {
					Text("Extra screen (virtual)").tag(ShareSource.extraScreen)
				}
				if session.source == .picked {
					Text("Window or app").tag(ShareSource.picked)
				}
			}
			.pickerStyle(.inline)

			Divider()
			Toggle(
				"Extra screen (virtual)",
				isOn: Binding(
					get: { session.isExtraScreenOn },
					set: { session.setExtraScreen($0) }))
			Button("Choose window or app…") { session.chooseWindowOrApp() }
		}
	}

	private var qualityMenu: some View {
		Menu("Quality") {
			Picker("Mode", selection: $session.settings.mode) {
				ForEach(CaptureMode.allCases, id: \.self) { Text($0.label).tag($0) }
			}
			.pickerStyle(.inline)

			Picker("Resolution", selection: $session.settings.resolution) {
				ForEach(ResolutionPreset.allCases, id: \.self) { Text($0.label).tag($0) }
			}
			.pickerStyle(.inline)
			.disabled(!session.canChangeSessionFixedSettings)

			Picker("Bitrate ceiling", selection: $session.settings.bitrate) {
				ForEach(BitrateCeiling.allCases, id: \.self) {
					Text(verbatim: $0.label(for: session.settings.mode)).tag($0)
				}
			}
			.pickerStyle(.inline)

			Picker("Codec", selection: $session.settings.codec) {
				ForEach(VideoCodecChoice.allCases, id: \.self) { Text($0.label).tag($0) }
			}
			.pickerStyle(.inline)
			.disabled(!session.canChangeSessionFixedSettings)
		}
	}

	private var shareSelection: Binding<ShareSource> {
		Binding(get: { session.source }, set: { session.share($0) })
	}

	private func open(_ id: String) {
		openWindow(id: id)
		NSApp.activate(ignoringOtherApps: true)
	}

	private func openScreenRecordingSettings() {
		if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
			NSWorkspace.shared.open(url)
		}
	}
}
