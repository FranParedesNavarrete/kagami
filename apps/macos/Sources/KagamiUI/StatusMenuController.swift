import AppKit
import KagamiCore
import KagamiMedia
import Observation

/// Item con accion en cierre: evita un target/selector por entrada.
@MainActor
final class ActionMenuItem: NSMenuItem {
	private let handler: () -> Void

	init(title: String, key: String = "", handler: @escaping () -> Void) {
		self.handler = handler
		super.init(title: title, action: #selector(fire), keyEquivalent: key)
		target = self
	}

	required init(coder: NSCoder) { fatalError("init(coder:) no se usa") }

	@objc private func fire() { handler() }
}

/// Dueño del icono de la barra de menus y de su `NSMenu`.
///
/// El menu se construye UNA vez y los cambios de estado mutan los items en
/// su sitio (titulo, visibilidad, marca, habilitado). Reconstruirlo mientras
/// esta abierto —lo que hacia `MenuBarExtra` en cada tick de las
/// estadisticas— cierra los submenus abiertos.
@MainActor
public final class StatusMenuController: NSObject, NSMenuDelegate {
	private let session: SenderSession
	private let windows: WindowCoordinator
	private let statusItem: NSStatusItem
	let menu = NSMenu()
	private var openMenus = 0
	private var currentIconVariant: MenuBarIcon.Variant?
	private var displaySignature: [CGDirectDisplayID] = []
	private var displaysDirty = false

	// Estado
	private let statusLine = NSMenuItem()
	private let statsLine = NSMenuItem()
	private let noticeLine = NSMenuItem()
	private let permissionItem: ActionMenuItem

	// Sesion
	private let connectItem: ActionMenuItem
	private let cancelItem: ActionMenuItem
	private let pauseItem: ActionMenuItem
	private let resumeItem: ActionMenuItem
	private let stopItem: ActionMenuItem

	// Compartir
	let shareItem = NSMenuItem()
	let shareMenu = NSMenu()
	private var displayItems: [ActionMenuItem] = []
	private let extraSelectionItem: ActionMenuItem
	private let pickedSelectionItem: ActionMenuItem
	private let shareSeparator = NSMenuItem.separator()
	private let extraToggleItem: ActionMenuItem
	private let chooseWindowItem: ActionMenuItem

	// Calidad
	let qualityItem = NSMenuItem()
	let qualityMenu = NSMenu()
	private var modeItems: [CaptureMode: ActionMenuItem] = [:]
	private var resolutionItems: [ResolutionPreset: ActionMenuItem] = [:]
	private var bitrateItems: [BitrateCeiling: ActionMenuItem] = [:]
	private var codecItems: [VideoCodecChoice: ActionMenuItem] = [:]

	private let audioItem: ActionMenuItem

	public init(session: SenderSession, windows: WindowCoordinator) {
		self.session = session
		self.windows = windows
		statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)

		permissionItem = ActionMenuItem(title: String(localized: "Open Screen Recording settings…")) {
			if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
				NSWorkspace.shared.open(url)
			}
		}
		connectItem = ActionMenuItem(title: String(localized: "Connect to TV…"), key: "k") { windows.showConnect() }
		cancelItem = ActionMenuItem(title: String(localized: "Cancel")) { session.stop() }
		pauseItem = ActionMenuItem(title: String(localized: "Pause sharing")) { session.pause() }
		resumeItem = ActionMenuItem(title: String(localized: "Resume sharing")) { session.resume() }
		stopItem = ActionMenuItem(title: String(localized: "Stop sharing")) { session.stop() }
		extraSelectionItem = ActionMenuItem(title: String(localized: "Extra screen (virtual)")) { session.share(.extraScreen) }
		pickedSelectionItem = ActionMenuItem(title: String(localized: "Window or app")) { session.share(.picked) }
		extraToggleItem = ActionMenuItem(title: String(localized: "Extra screen (virtual)")) {
			session.setExtraScreen(!session.isExtraScreenOn)
		}
		chooseWindowItem = ActionMenuItem(title: String(localized: "Choose window or app…")) { session.chooseWindowOrApp() }
		audioItem = ActionMenuItem(title: String(localized: "Include system audio")) {
			session.settings.includeSystemAudio.toggle()
		}
		super.init()

		menu.autoenablesItems = false
		menu.delegate = self
		shareMenu.autoenablesItems = false
		shareMenu.delegate = self
		qualityMenu.autoenablesItems = false
		qualityMenu.delegate = self
		buildMenu()
		statusItem.menu = menu
		statusItem.button?.setAccessibilityLabel("kagami")
		observe()
	}

	// MARK: Construccion (una sola vez)

	private func buildMenu() {
		[statusLine, statsLine, noticeLine].forEach { $0.isEnabled = false }
		[statsLine, noticeLine, permissionItem].forEach { $0.isHidden = true }
		[statusLine, statsLine, noticeLine, permissionItem].forEach(menu.addItem)
		menu.addItem(.separator())
		[connectItem, cancelItem, pauseItem, resumeItem, stopItem].forEach(menu.addItem)
		menu.addItem(.separator())

		shareItem.title = String(localized: "Share")
		shareItem.submenu = shareMenu
		menu.addItem(shareItem)
		buildShareMenu()

		qualityItem.title = String(localized: "Quality")
		qualityItem.submenu = qualityMenu
		menu.addItem(qualityItem)
		buildQualityMenu()

		menu.addItem(audioItem)
		menu.addItem(.separator())
		menu.addItem(
			ActionMenuItem(title: String(localized: "Open kagami in browser")) { [windows] in
				let address = UserDefaults.standard.string(forKey: AppSettings.serverURLKey) ?? ""
				if let url = ServerEndpoint.webURL(from: address) {
					NSWorkspace.shared.open(url)
				} else {
					windows.showSettings()
				}
			})
		menu.addItem(ActionMenuItem(title: String(localized: "Settings…"), key: ",") { [windows] in windows.showSettings() })
		menu.addItem(
			ActionMenuItem(title: String(localized: "Quit kagami"), key: "q") { NSApplication.shared.terminate(nil) })
	}

	private func buildShareMenu() {
		shareMenu.addItem(sectionHeader(String(localized: "Display")))
		rebuildDisplayItems()
		shareMenu.addItem(extraSelectionItem)
		shareMenu.addItem(pickedSelectionItem)
		shareMenu.addItem(shareSeparator)
		shareMenu.addItem(extraToggleItem)
		shareMenu.addItem(chooseWindowItem)
	}

	private func buildQualityMenu() {
		qualityMenu.addItem(sectionHeader(String(localized: "Mode")))
		for mode in CaptureMode.allCases {
			let item = ActionMenuItem(title: mode.label) { [session] in session.settings.mode = mode }
			modeItems[mode] = item
			qualityMenu.addItem(item)
		}
		qualityMenu.addItem(.separator())
		qualityMenu.addItem(sectionHeader(String(localized: "Resolution")))
		for preset in ResolutionPreset.allCases {
			let item = ActionMenuItem(title: preset.label) { [session] in session.settings.resolution = preset }
			resolutionItems[preset] = item
			qualityMenu.addItem(item)
		}
		qualityMenu.addItem(.separator())
		qualityMenu.addItem(sectionHeader(String(localized: "Bitrate ceiling")))
		for ceiling in BitrateCeiling.allCases {
			let item = ActionMenuItem(title: ceiling.label(for: session.settings.mode)) { [session] in
				session.settings.bitrate = ceiling
			}
			bitrateItems[ceiling] = item
			qualityMenu.addItem(item)
		}
		qualityMenu.addItem(.separator())
		qualityMenu.addItem(sectionHeader(String(localized: "Codec")))
		for codec in VideoCodecChoice.allCases {
			let item = ActionMenuItem(title: codec.label) { [session] in session.settings.codec = codec }
			codecItems[codec] = item
			qualityMenu.addItem(item)
		}
	}

	private func sectionHeader(_ title: String) -> NSMenuItem { NSMenuItem.sectionHeader(title: title) }

	/// Solo se llama con el menu cerrado (o al abrir el submenu): cambiar la
	/// lista de pantallas con el submenu abierto lo haria saltar.
	private func rebuildDisplayItems() {
		for item in displayItems { shareMenu.removeItem(item) }
		let anchor = shareMenu.items.isEmpty ? 0 : 1
		displayItems = session.physicalDisplays.enumerated().map { offset, display in
			let item = ActionMenuItem(title: "\(display.name) (\(display.pixelWidth)×\(display.pixelHeight))") { [session] in
				session.share(.display(display.id))
			}
			item.representedObject = display.id
			shareMenu.insertItem(item, at: anchor + offset)
			return item
		}
		displaySignature = session.physicalDisplays.map(\.id)
		displaysDirty = false
	}

	// MARK: Actualizacion en sitio

	private func observe() {
		withObservationTracking {
			apply()
		} onChange: { [weak self] in
			Task { @MainActor in self?.observe() }
		}
	}

	/// Vuelca el estado de la sesion en los items existentes. Lee todo lo que
	/// pinta para que Observation vuelva a llamar cuando cambie.
	func apply() {
		let phase = session.phase
		let settings = session.settings
		let source = session.source
		let extraOn = session.isExtraScreenOn

		statusLine.title = StatusText.line(for: phase)
		if case .sharing = phase, session.stats.width > 0 {
			statsLine.title = session.stats.summary
			statsLine.isHidden = false
		} else {
			statsLine.isHidden = true
		}
		if let notice = session.notice {
			noticeLine.title = StatusText.notice(notice)
			noticeLine.isHidden = false
		} else {
			noticeLine.isHidden = true
		}
		if case .failed(.permissionDenied) = phase { permissionItem.isHidden = false } else { permissionItem.isHidden = true }

		applySessionControls(phase)

		let ids = session.physicalDisplays.map(\.id)
		if ids != displaySignature { displaysDirty = true }
		if displaysDirty, openMenus == 0 { rebuildDisplayItems() }
		for item in displayItems {
			item.state = source == .display(item.representedObject as? CGDirectDisplayID ?? 0) ? .on : .off
		}
		extraSelectionItem.isHidden = !extraOn
		extraSelectionItem.state = source == .extraScreen ? .on : .off
		pickedSelectionItem.isHidden = source != .picked
		pickedSelectionItem.state = source == .picked ? .on : .off
		extraToggleItem.state = extraOn ? .on : .off

		let canChangeFixed = session.canChangeSessionFixedSettings
		for (mode, item) in modeItems { item.state = settings.mode == mode ? .on : .off }
		for (preset, item) in resolutionItems {
			item.state = settings.resolution == preset ? .on : .off
			item.isEnabled = canChangeFixed
		}
		for (ceiling, item) in bitrateItems {
			item.state = settings.bitrate == ceiling ? .on : .off
			item.title = ceiling.label(for: settings.mode)
		}
		for (codec, item) in codecItems {
			item.state = settings.codec == codec ? .on : .off
			item.isEnabled = canChangeFixed
		}
		audioItem.state = settings.includeSystemAudio ? .on : .off

		let variant = MenuBarIcon.variant(for: phase)
		if variant != currentIconVariant {
			currentIconVariant = variant
			statusItem.button?.image = MenuBarIcon.image(for: variant)
		}
	}

	private func applySessionControls(_ phase: SessionPhase) {
		var visible: Set<ObjectIdentifier> = []
		func show(_ items: ActionMenuItem...) { items.forEach { visible.insert(ObjectIdentifier($0)) } }
		switch phase {
		case .connecting, .negotiating: show(cancelItem)
		case .reconnecting, .peerAway: show(stopItem)
		case .sharing: show(pauseItem, stopItem)
		case .paused: show(resumeItem, stopItem)
		default: show(connectItem)
		}
		for item in [connectItem, cancelItem, pauseItem, resumeItem, stopItem] {
			item.isHidden = !visible.contains(ObjectIdentifier(item))
		}
	}

	// MARK: NSMenuDelegate

	public func menuWillOpen(_ menu: NSMenu) {
		openMenus += 1
	}

	public func menuDidClose(_ menu: NSMenu) {
		openMenus = max(0, openMenus - 1)
		if openMenus == 0, displaysDirty { apply() }
	}

	public func menuNeedsUpdate(_ menu: NSMenu) {
		// Al abrir el menu raiz todavia no hay nada abierto: es seguro
		// refrescar las pantallas y el titulo del bitrate.
		if menu === self.menu {
			session.refreshDisplays()
			if openMenus == 0 { apply() }
		}
	}
}
