import KagamiCore
import ServiceManagement
import SwiftUI

struct SettingsView: View {
	@AppStorage(AppSettings.serverURLKey) private var serverURL = ""
	@State private var launchAtLogin = SMAppService.mainApp.status == .enabled
	@State private var loginError: String?

	var body: some View {
		Form {
			Section {
				TextField("Server address", text: $serverURL, prompt: Text(verbatim: "https://kagami.example.lan"))
					.autocorrectionDisabled()
				if !serverURL.isEmpty, ServerEndpoint.websocketURL(from: serverURL) == nil {
					Text("That does not look like a valid address.")
						.font(.callout)
						.foregroundStyle(.red)
				}
				Text("The same address you open on the TV. Without a scheme, https is assumed.")
					.font(.callout)
					.foregroundStyle(.secondary)
			}
			Section {
				Toggle("Launch at login", isOn: $launchAtLogin)
					.onChange(of: launchAtLogin) { _, enabled in setLaunchAtLogin(enabled) }
				if let loginError {
					Text(verbatim: loginError).font(.callout).foregroundStyle(.red)
				}
			}
		}
		.formStyle(.grouped)
		.frame(width: 420)
		.padding(.vertical, 8)
	}

	private func setLaunchAtLogin(_ enabled: Bool) {
		do {
			if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
			loginError = nil
		} catch {
			loginError = error.localizedDescription
			launchAtLogin = SMAppService.mainApp.status == .enabled
		}
	}
}
