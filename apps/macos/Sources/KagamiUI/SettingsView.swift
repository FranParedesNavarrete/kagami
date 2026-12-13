import KagamiCore
import KagamiMedia
import ServiceManagement
import SwiftUI

struct SettingsView: View {
	@Bindable var session: SenderSession
	let updater: AppUpdater
	@AppStorage(AppSettings.serverURLKey) private var serverURL = ""
	@State private var launchAtLogin = SMAppService.mainApp.status == .enabled
	@State private var loginError: String?

	private var addressInvalid: Bool { !serverURL.isEmpty && ServerEndpoint.websocketURL(from: serverURL) == nil }

	var body: some View {
		VStack(alignment: .leading, spacing: 22) {
			HStack(spacing: 12) {
				KagamiMark().frame(width: 30, height: 30)
				Text("kagami Settings")
					.font(Brand.display(18))
					.foregroundStyle(Brand.silver)
			}

			VStack(alignment: .leading, spacing: 8) {
				Text("Server address")
					.font(.system(size: 12, weight: .medium, design: .rounded))
					.foregroundStyle(Brand.muted)
				TextField("", text: $serverURL, prompt: Text(verbatim: "https://kagami.example.lan").foregroundStyle(Brand.faint))
					.textFieldStyle(.plain)
					.font(Brand.mono(14, weight: .regular))
					.foregroundStyle(Brand.silver)
					.autocorrectionDisabled()
					.padding(.horizontal, 12)
					.padding(.vertical, 10)
					.background(Brand.surfaceRaised, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
					.overlay(
						RoundedRectangle(cornerRadius: 10, style: .continuous)
							.strokeBorder(addressInvalid ? Brand.coral : Brand.line, lineWidth: 1))
				if addressInvalid {
					Text("That does not look like a valid address.")
						.font(.system(size: 12, design: .rounded))
						.foregroundStyle(Brand.coral)
				}
				Text("The same address you open on the TV. Without a scheme, https is assumed.")
					.font(.system(size: 12, design: .rounded))
					.foregroundStyle(Brand.faint)
					.fixedSize(horizontal: false, vertical: true)
			}

			VStack(alignment: .leading, spacing: 8) {
				SettingsToggleRow(title: "Show cursor", isOn: $session.settings.showsCursor)
				SettingsToggleRow(
					title: "Mute audio on this Mac", isOn: $session.settings.muteLocalAudio,
					enabled: SystemAudioTap.isSupported)
				Text(
					SystemAudioTap.isSupported
						? LocalizedStringKey("Only with System audio: the sound plays on the TV and is muted on this Mac.")
						: LocalizedStringKey("Requires macOS 14.2 or later.")
				)
					.font(.system(size: 12, design: .rounded))
					.foregroundStyle(Brand.faint)
					.fixedSize(horizontal: false, vertical: true)
			}

			VStack(alignment: .leading, spacing: 8) {
				HStack {
					Text("Launch at login")
						.font(.system(size: 13, design: .rounded))
						.foregroundStyle(Brand.silver)
					Spacer()
					Toggle("", isOn: $launchAtLogin)
						.labelsHidden()
						.toggleStyle(.switch)
						.tint(Brand.mint)
						.onChange(of: launchAtLogin) { _, enabled in setLaunchAtLogin(enabled) }
				}
				.padding(.horizontal, 14)
				.padding(.vertical, 11)
				.background(Brand.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
				.overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Brand.line, lineWidth: 1))
				if let loginError {
					Text(verbatim: loginError)
						.font(.system(size: 12, design: .rounded))
						.foregroundStyle(Brand.coral)
				}
			}

			if updater.isSupported { updateSection }
		}
		.padding(.horizontal, 28)
		.padding(.top, 48)
		.padding(.bottom, 26)
		.frame(width: 420)
		.background(Brand.ink.ignoresSafeArea())
	}

	private var updateSection: some View {
		let status = UpdateText.status(state: updater.state, available: updater.available)
		let failed = if case .failed = updater.state { true } else { false }
		return VStack(alignment: .leading, spacing: 8) {
			HStack {
				VStack(alignment: .leading, spacing: 3) {
					Text("Version \(updater.currentVersion?.description ?? "?")")
						.font(.system(size: 13, design: .rounded))
						.foregroundStyle(Brand.silver)
					if !status.isEmpty {
						Text(verbatim: status)
							.font(.system(size: 12, design: .rounded))
							.foregroundStyle(failed ? Brand.coral : Brand.faint)
							.fixedSize(horizontal: false, vertical: true)
					}
				}
				Spacer(minLength: 12)
				if let available = updater.available {
					Button("Update to \(available.version.description)") { updater.install() }
						.disabled(updater.isBusy)
				} else {
					Button("Check for updates") { Task { await updater.checkNow() } }
						.disabled(updater.isBusy)
				}
			}
			.padding(.horizontal, 14)
			.padding(.vertical, 11)
			.background(Brand.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
			.overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Brand.line, lineWidth: 1))
		}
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

private struct SettingsToggleRow: View {
	let title: LocalizedStringKey
	@Binding var isOn: Bool
	var enabled = true

	var body: some View {
		HStack {
			Text(title)
				.font(.system(size: 13, design: .rounded))
				.foregroundStyle(Brand.silver)
			Spacer()
			Toggle("", isOn: $isOn)
				.labelsHidden()
				.toggleStyle(.switch)
				.tint(Brand.mint)
				.disabled(!enabled)
		}
		.padding(.horizontal, 14)
		.padding(.vertical, 11)
		.background(Brand.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
		.overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Brand.line, lineWidth: 1))
	}
}
