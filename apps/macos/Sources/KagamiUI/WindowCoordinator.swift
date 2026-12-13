import AppKit
import KagamiMedia
import SwiftUI

/// Ventana sin marco visible: contenido a pantalla completa bajo una barra de
/// titulo transparente. Esc la cierra.
private final class BrandWindow: NSWindow {
	override func cancelOperation(_ sender: Any?) { performClose(sender) }
}

/// Aloja las ventanas SwiftUI (conectar, ajustes) en `NSWindow`.
@MainActor
public final class WindowCoordinator: NSObject, NSWindowDelegate {
	private let session: SenderSession
	private let updater: AppUpdater
	private var connectWindow: NSWindow?
	private var settingsWindow: NSWindow?

	public init(session: SenderSession, updater: AppUpdater) {
		self.session = session
		self.updater = updater
	}

	public func showConnect() {
		// Vista nueva en cada apertura: sin codigo ni error de un intento anterior.
		let view = ConnectView(
			session: session,
			onClose: { [weak self] in self?.connectWindow?.close() },
			onOpenSettings: { [weak self] in
				self?.connectWindow?.close()
				self?.showSettings()
			})
		show(&connectWindow, title: String(localized: "Connect to TV"), content: view)
	}

	public func showSettings() {
		show(&settingsWindow, title: String(localized: "kagami Settings"), content: SettingsView(session: session, updater: updater))
	}

	private func show(_ slot: inout NSWindow?, title: String, content: some View) {
		let window = slot ?? makeWindow(title: title)
		slot = window
		let host = NSHostingController(rootView: content.preferredColorScheme(.dark))
		host.sizingOptions = [.preferredContentSize]
		window.contentViewController = host
		if !window.isVisible { window.center() }
		NSApp.activate(ignoringOtherApps: true)
		window.makeKeyAndOrderFront(nil)
	}

	private func makeWindow(title: String) -> NSWindow {
		let window = BrandWindow(
			contentRect: NSRect(x: 0, y: 0, width: 360, height: 400),
			styleMask: [.titled, .closable, .fullSizeContentView],
			backing: .buffered, defer: false)
		window.title = title
		window.titleVisibility = .hidden
		window.titlebarAppearsTransparent = true
		window.isMovableByWindowBackground = true
		window.isReleasedWhenClosed = false
		window.appearance = NSAppearance(named: .darkAqua)
		window.backgroundColor = NSColor(red: 10 / 255, green: 14 / 255, blue: 13 / 255, alpha: 1)
		window.collectionBehavior = [.moveToActiveSpace]
		window.standardWindowButton(.miniaturizeButton)?.isHidden = true
		window.standardWindowButton(.zoomButton)?.isHidden = true
		window.delegate = self
		return window
	}
}
