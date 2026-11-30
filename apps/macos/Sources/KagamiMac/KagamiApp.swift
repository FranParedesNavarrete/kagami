import AppKit
import KagamiCore
import KagamiMedia
import SwiftUI

/// Compartida con el AppDelegate: al salir hay que cerrar la sesion con
/// `leave` y cierre limpio antes de terminar el proceso.
@MainActor let appSession = SenderSession()

final class AppDelegate: NSObject, NSApplicationDelegate {
	func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
		Task { @MainActor in
			await appSession.shutdown()
			NSApp.reply(toApplicationShouldTerminate: true)
		}
		return .terminateLater
	}

	func applicationDidFinishLaunching(_ notification: Notification) {
		// Con el .app lo marca LSUIElement; esto cubre `swift run`.
		NSApp.setActivationPolicy(.accessory)
	}
}

@main
struct KagamiApp: App {
	@NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
	private var session: SenderSession { appSession }

	var body: some Scene {
		MenuBarExtra {
			MenuContent(session: session)
		} label: {
			Image(systemName: menuBarSymbol)
		}
		.menuBarExtraStyle(.menu)

		Window("Connect to TV", id: WindowID.connect) {
			ConnectView(session: session)
		}
		.windowResizability(.contentSize)

		Window("kagami Settings", id: WindowID.settings) {
			SettingsView()
		}
		.windowResizability(.contentSize)
	}

	private var menuBarSymbol: String {
		switch session.phase {
		case .sharing: "tv.fill"
		case .paused: "pause.circle"
		case .connecting, .negotiating: "tv.badge.wifi"
		default: "tv"
		}
	}
}

enum WindowID {
	static let connect = "connect"
	static let settings = "settings"
}

enum AppSettings {
	static let serverURLKey = "serverURL"
}
