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
	private let updater: AppUpdater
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
	private let cursorItem: ActionMenuItem
	private let updateItem: ActionMenuItem

	// Calidad
	let qualityItem = NSMenuItem()
	let qualityMenu = NSMenu()
	private var modeItems: [CaptureMode: ActionMenuItem] = [:]
	private var resolutionItems: [ResolutionPreset: ActionMenuItem] = [:]
	private var bitrateItems: [BitrateCeiling: ActionMenuItem] = [:]
	private var codecItems: [VideoCodecChoice: ActionMenuItem] = [:]

	// Aspecto
	let aspectItem = NSMenuItem()
	let aspectMenu = NSMenu()
	private var aspectItems: [AspectMode: ActionMenuItem] = [:]

	// Audio
	let audioItem = NSMenuItem()
	let audioMenu = NSMenu()
	private let systemAudioItem: ActionMenuItem
	private let noAudioItem: ActionMenuItem
	private let muteLocalItem: ActionMenuItem
	private let noDevicesItem = NSMenuItem()
	private var audioDeviceItems: [ActionMenuItem] = []
	private var audioSignature: [String] = []
	private var audioDirty = false

	public init(session: SenderSession, windows: WindowCoordinator, updater: AppUpdater) {
		self.session = session
		self.windows = windows
		self.updater = updater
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
		systemAudioItem = ActionMenuItem(title: String(localized: "System audio (built-in)")) {
			session.settings.audioSource = .system
		}
		noAudioItem = ActionMenuItem(title: String(localized: "No audio")) { session.settings.audioSource = .none }
		muteLocalItem = ActionMenuItem(title: String(localized: "Mute audio on this Mac")) {
			session.settings.muteLocalAudio.toggle()
		}
		cursorItem = ActionMenuItem(title: String(localized: "Show cursor")) { session.settings.showsCursor.toggle() }
		updateItem = ActionMenuItem(title: String(localized: "Check for updates…")) {
			if updater.available != nil {
				updater.install()
			} else {
				Task { @MainActor in
					await updater.checkNow()
					updater.presentManualResult()
				}
			}
		}
		super.init()

		menu.autoenablesItems = false
		menu.delegate = self
		shareMenu.autoenablesItems = false
		shareMenu.delegate = self
		qualityMenu.autoenablesItems = false
		qualityMenu.delegate = self
		aspectMenu.autoenablesItems = false
		aspectMenu.delegate = self
		audioMenu.autoenablesItems = false
		audioMenu.delegate = self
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

		aspectItem.title = String(localized: "Aspect")
		aspectItem.submenu = aspectMenu
		menu.addItem(aspectItem)
		buildAspectMenu()

		audioItem.title = String(localized: "Audio")
		audioItem.submenu = audioMenu
		menu.addItem(audioItem)
		buildAudioMenu()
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
		updateItem.isHidden = !updater.isSupported
		menu.addItem(updateItem)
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
		shareMenu.addItem(.separator())
		shareMenu.addItem(cursorItem)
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

	private func buildAspectMenu() {
		for mode in AspectMode.menuOrder {
			let item = ActionMenuItem(title: mode.label) { [session] in session.settings.aspect = mode }
			aspectItems[mode] = item
			aspectMenu.addItem(item)
		}
	}

	private func buildAudioMenu() {
		audioMenu.addItem(sectionHeader(String(localized: "Audio source")))
		audioMenu.addItem(systemAudioItem)
		audioMenu.addItem(noAudioItem)
		audioMenu.addItem(.separator())
		audioMenu.addItem(muteLocalItem)
		audioMenu.addItem(.separator())
		audioMenu.addItem(sectionHeader(String(localized: "Input devices")))
		noDevicesItem.title = String(localized: "No input devices found")
		noDevicesItem.isEnabled = false
		audioMenu.addItem(noDevicesItem)
		rebuildAudioDeviceItems()
	}

	/// Como las pantallas: solo con el menu cerrado, porque tocar la lista con
	/// el submenu abierto lo haria saltar.
	private func rebuildAudioDeviceItems() {
		for item in audioDeviceItems { audioMenu.removeItem(item) }
		let anchor = audioMenu.index(of: noDevicesItem)
		var entries: [(uid: String, title: String, available: Bool)] = session.audioDevices.map { ($0.uid, $0.name, true) }
		// El dispositivo elegido sigue en la lista aunque no este conectado.
		if case .device(let uid, let name) = session.settings.audioSource, !entries.contains(where: { $0.uid == uid }) {
			entries.append((uid, String(localized: "\(name) (not connected)"), false))
		}
		audioDeviceItems = entries.enumerated().map { offset, entry in
			let name = session.audioDevices.first { $0.uid == entry.uid }?.name ?? entry.title
			let item = ActionMenuItem(title: entry.title) { [session] in
				session.settings.audioSource = .device(uid: entry.uid, name: name)
			}
			item.representedObject = entry.uid
			audioMenu.insertItem(item, at: anchor + offset)
			return item
		}
		noDevicesItem.isHidden = !entries.isEmpty
		audioSignature = entries.map(\.uid)
		audioDirty = false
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

		let audioIDs = session.audioDevices.map(\.uid) + [settings.audioSource.deviceUID].compactMap { $0 }
		if Set(audioIDs) != Set(audioSignature) { audioDirty = true }
		if audioDirty, openMenus == 0 { rebuildAudioDeviceItems() }
		systemAudioItem.state = settings.audioSource == .system ? .on : .off
		noAudioItem.state = settings.audioSource == .none ? .on : .off
		cursorItem.state = settings.showsCursor ? .on : .off
		muteLocalItem.state = settings.muteLocalAudio ? .on : .off
		muteLocalItem.isEnabled = SystemAudioTap.isSupported && settings.audioSource == .system
		for item in audioDeviceItems { item.state = settings.audioSource.deviceUID == item.representedObject as? String ? .on : .off }
		for (mode, item) in aspectItems { item.state = settings.aspect == mode ? .on : .off }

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

		applyUpdateItem()

		let variant = MenuBarIcon.variant(for: phase)
		if variant != currentIconVariant {
			currentIconVariant = variant
			statusItem.button?.image = MenuBarIcon.image(for: variant)
		}
	}

	private func applyUpdateItem() {
		let state = updater.state
		let available = updater.available
		updateItem.isEnabled = !updater.isBusy
		switch state {
		case .checking, .downloading, .verifying, .installing:
			updateItem.title = UpdateText.status(state: state, available: available)
		default:
			if let available {
				updateItem.title = String(localized: "Update to \(available.version.description)…")
			} else {
				updateItem.title = String(localized: "Check for updates…")
			}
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
		if openMenus == 0, displaysDirty || audioDirty { apply() }
	}

	public func menuNeedsUpdate(_ menu: NSMenu) {
		// Al abrir el menu raiz todavia no hay nada abierto: es seguro
		// refrescar las pantallas y el titulo del bitrate.
		if menu === self.menu {
			session.refreshDisplays()
			session.refreshAudioDevices()
			if openMenus == 0 { apply() }
		}
	}
}
