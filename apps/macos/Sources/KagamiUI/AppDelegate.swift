import AppKit
import KagamiMedia
import SwiftUI

/// Compartida con el AppDelegate: al salir hay que cerrar la sesion con
/// `leave` y cierre limpio antes de terminar el proceso.
@MainActor let appSession = SenderSession()

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
	private var statusMenu: StatusMenuController?
	private let updater = AppUpdater(session: appSession)
	private lazy var windows = WindowCoordinator(session: appSession, updater: updater)

	func applicationDidFinishLaunching(_ notification: Notification) {
		// Con el .app lo marca LSUIElement; esto cubre `swift run`.
		NSApp.setActivationPolicy(.accessory)
		installMainMenu()
		statusMenu = StatusMenuController(session: appSession, windows: windows, updater: updater)
		updater.startPeriodicChecks()
	}

	func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
		Task { @MainActor in
			await appSession.shutdown()
			NSApp.reply(toApplicationShouldTerminate: true)
		}
		return .terminateLater
	}

	/// Una app sin menu principal no recibe ⌘V/⌘C/⌘W en sus campos de texto
	/// (los atajos de edicion se resuelven por el menu), y el campo del codigo
	/// tiene que admitir pegar.
	private func installMainMenu() {
		let main = NSMenu()

		let appItem = NSMenuItem()
		let appMenu = NSMenu()
		appMenu.addItem(withTitle: String(localized: "Quit kagami"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
		appItem.submenu = appMenu
		main.addItem(appItem)

		let editItem = NSMenuItem()
		let edit = NSMenu(title: "Edit")
		edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
		edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
		edit.addItem(.separator())
		edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
		edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
		edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
		edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
		editItem.submenu = edit
		main.addItem(editItem)

		let windowItem = NSMenuItem()
		let window = NSMenu(title: "Window")
		window.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
		windowItem.submenu = window
		main.addItem(windowItem)

		NSApp.mainMenu = main
	}
}

/// Punto de entrada AppKit: sin escena SwiftUI de barra de menus.
@MainActor private var retainedDelegate: AppDelegate?

@MainActor
public func runKagamiApp() {
	let app = NSApplication.shared
	let delegate = AppDelegate()
	retainedDelegate = delegate
	app.delegate = delegate
	app.run()
}
