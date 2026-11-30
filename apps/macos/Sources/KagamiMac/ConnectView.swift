import KagamiCore
import KagamiMedia
import SwiftUI

struct ConnectView: View {
	var session: SenderSession
	@Environment(\.dismiss) private var dismiss
	@Environment(\.openWindow) private var openWindow
	@AppStorage(AppSettings.serverURLKey) private var serverURL = ""
	@State private var code = ""
	@FocusState private var focused: Bool

	var body: some View {
		VStack(alignment: .leading, spacing: 14) {
			Text("Enter the code shown on the TV")
				.font(.headline)
			TextField("Room code", text: $code)
				.font(.system(size: 32, weight: .semibold, design: .monospaced))
				.multilineTextAlignment(.center)
				.textFieldStyle(.roundedBorder)
				.focused($focused)
				.onChange(of: code) { _, value in
					// Mayusculas y solo el alfabeto de la tele; admite pegar.
					let normalized = RoomCode.normalize(value)
					if normalized != value { code = normalized }
				}
				.onSubmit(connect)
			if serverURL.trimmingCharacters(in: .whitespaces).isEmpty {
				Text("Set the server address in Settings first.")
					.font(.callout)
					.foregroundStyle(.secondary)
				Button("Open Settings…") {
					openWindow(id: WindowID.settings)
					dismiss()
				}
			}
			HStack {
				Spacer()
				Button("Cancel", role: .cancel) { dismiss() }
					.keyboardShortcut(.cancelAction)
				Button("Connect", action: connect)
					.keyboardShortcut(.defaultAction)
					.disabled(!RoomCode.isValid(code) || serverURL.isEmpty)
			}
		}
		.padding(20)
		.frame(width: 320)
		.onAppear { focused = true }
	}

	private func connect() {
		guard RoomCode.isValid(code) else { return }
		session.connect(code: code, serverURL: serverURL)
		code = ""
		dismiss()
	}
}
