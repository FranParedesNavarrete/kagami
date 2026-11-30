import AppKit
import Foundation
import KagamiCore
import KagamiVirtualDisplay
import Observation
@preconcurrency import ScreenCaptureKit

public struct DisplayInfo: Identifiable, Equatable, Sendable {
	public let id: CGDirectDisplayID
	public let name: String
	public let pixelWidth: Int
	public let pixelHeight: Int
	public let isVirtual: Bool
}

public enum ShareSource: Hashable, Sendable {
	case display(CGDirectDisplayID)
	/// La pantalla virtual creada por kagami (la tele como monitor extra).
	case extraScreen
	/// Ventana o app elegida en el selector del sistema.
	case picked
}

/// Orquesta una sesion de emision: señalizacion + captura + WebRTC. Es el
/// unico sitio que une las tres piezas; la UI solo lee su estado.
@MainActor
@Observable
public final class SenderSession {
	public private(set) var phase: SessionPhase = .idle
	public private(set) var stats = StreamStats()
	public private(set) var source: ShareSource = .display(CGMainDisplayID())
	public private(set) var displays: [DisplayInfo] = []
	/// Aviso no fatal (p. ej. la pantalla virtual no esta disponible).
	public private(set) var notice: Notice?

	public enum Notice: Equatable, Sendable {
		case virtualDisplayUnavailable
		case virtualDisplayFailed(String)
		case shareFailed(String)
	}

	public var settings: QualitySettings {
		didSet {
			guard settings != oldValue else { return }
			if let data = try? JSONEncoder().encode(settings) { defaults.set(data, forKey: Self.settingsKey) }
			applyLiveSettings(old: oldValue)
		}
	}

	private static let settingsKey = "qualitySettings"
	private let defaults: UserDefaults
	private var client: SignalingClient?
	private var engine: MediaEngine?
	private var capture: ScreenCapture?
	private var peer: MirrorPeer?
	private var runTask: Task<Void, Never>?
	private var statsTask: Task<Void, Never>?
	private var virtualDisplay: VirtualDisplay?
	private var pickedFilter: SCContentFilter?
	private var offerSent = false
	private var recoveryTask: Task<Void, Never>?
	private var lastIceState: IceState = .disconnected
	private var pendingCandidates: [ICECandidate] = []
	private var screenObserver: NSObjectProtocol?

	public var isExtraScreenOn: Bool { virtualDisplay != nil }

	#if DEBUG
		/// Solo para tests de UI: fija fase y estadisticas sin abrir una sesion real.
		public func setStateForTesting(phase: SessionPhase, stats: StreamStats) {
			self.phase = phase
			self.stats = stats
		}
	#endif

	/// Solo para pruebas: sustituye a ScreenCaptureKit por una fuente de
	/// frames sintetica (y salta el permiso de grabacion de pantalla).
	public var syntheticMediaSource: (@MainActor (MediaEngine) -> Void)?

	public init(defaults: UserDefaults = .standard) {
		self.defaults = defaults
		if let data = defaults.data(forKey: Self.settingsKey),
			let stored = try? JSONDecoder().decode(QualitySettings.self, from: data)
		{
			settings = stored
		} else {
			settings = QualitySettings()
		}
		refreshDisplays()
		screenObserver = NotificationCenter.default.addObserver(
			forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
		) { [weak self] _ in
			Task { @MainActor in self?.refreshDisplays() }
		}
	}

	// MARK: Pantallas

	public func refreshDisplays() {
		let virtualID = virtualDisplay?.displayID
		displays = NSScreen.screens.compactMap { screen in
			guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
			else { return nil }
			let id = CGDirectDisplayID(number.uint32Value)
			let size = ShareableDisplays.pixelSize(of: id)
			return DisplayInfo(
				id: id, name: screen.localizedName, pixelWidth: size.width, pixelHeight: size.height,
				isVirtual: id == virtualID)
		}
		// Si la pantalla elegida se desenchufo, vuelve a la principal.
		if case .display(let id) = source, !displays.contains(where: { $0.id == id }) {
			source = .display(CGMainDisplayID())
		}
	}

	/// Pantallas fisicas elegibles (la virtual tiene su propio interruptor).
	public var physicalDisplays: [DisplayInfo] { displays.filter { !$0.isVirtual } }

	public var sourceLabel: String {
		switch source {
		case .display(let id): displays.first { $0.id == id }?.name ?? "Display"
		case .extraScreen: "Extra screen"
		case .picked: "Window or app"
		}
	}

	// MARK: Ciclo de vida

	public func connect(code rawCode: String, serverURL: String) {
		guard !phase.isActive else { return }
		let code = RoomCode.normalize(rawCode)
		notice = nil
		guard RoomCode.isValid(code) else { return }
		guard let url = ServerEndpoint.websocketURL(from: serverURL) else {
			phase = SessionStateMachine.reduce(phase, .invalidServerURL)
			return
		}
		dispatch(.connectRequested(code: code))
		let needsPermissionCheck = syntheticMediaSource == nil
		runTask = Task {
			// Sin permiso, SCK falla de forma opaca: se comprueba antes y se pide.
			// CGPreflightScreenCaptureAccess puede dar falso negativo (cache de TCC
			// desfasada tras reinstalar); SCShareableContent es la prueba real.
			if needsPermissionCheck, !CGPreflightScreenCaptureAccess() {
				let granted = (try? await SCShareableContent.current) != nil
				if !granted {
					CGRequestScreenCaptureAccess()
					self.phase = SessionStateMachine.reduce(self.phase, .permissionDenied)
					return
				}
			}
			await self.run(code: code, url: url)
		}
	}

	public func stop() {
		guard phase.isActive else { return }
		dispatch(.stopRequested)
		Task { await teardown(sendLeave: true) }
	}

	/// Solo para pruebas: corta el WebSocket como lo haria una caida de red.
	public func simulateSignalingDrop() {
		Task { await client?.simulateAbnormalDrop() }
	}

	public func pause() {
		guard case .sharing = phase else { return }
		dispatch(.pauseRequested)
		engine?.setSystemAudio(enabled: false)
		Task { await capture?.stop() }
	}

	public func resume() {
		guard case .paused = phase else { return }
		dispatch(.resumeRequested)
		engine?.setSystemAudio(enabled: settings.includeSystemAudio)
		Task {
			do {
				try await capture?.start(filter: try await currentFilter())
			} catch {
				await fail(error)
			}
		}
	}

	private var isReconnecting: Bool {
		if case .reconnecting = phase { return true }
		return false
	}

	/// Cierre ordenado para salir de la app: `leave` + cierre limpio, para que
	/// la tele no espere los 60 s de gracia de un corte.
	public func shutdown() async {
		if phase.isActive { dispatch(.stopRequested) }
		await teardown(sendLeave: true)
		virtualDisplay = nil
	}

	private func dispatch(_ event: SessionEvent) {
		phase = SessionStateMachine.reduce(phase, event)
	}

	// MARK: Señalizacion

	private func run(code: String, url: URL) async {
		let client = SignalingClient(url: url)
		self.client = client
		do {
			try await client.connect()
			try await client.send(.joinRoom(code: code))
		} catch {
			dispatch(.socketUnreachable)
			await teardown(sendLeave: false)
			return
		}
		for await event in client.events {
			if Task.isCancelled { return }
			switch event {
			case .connected, .invalidMessage: break
			case .closed:
				dispatch(.socketClosed)
				await teardown(sendLeave: false)
			case .reconnecting:
				dispatch(.signalingLost)
			case .resumed:
				dispatch(.signalingResumed)
				// El video P2P pudo seguir vivo todo el corte: ICE no cambia de
				// estado y nadie avisaria de que ya se esta compartiendo.
				if lastIceState == .connected, case .negotiating = phase { dispatch(.mediaConnected) }
				signalingRestored()
			case .resumeFailed:
				dispatch(.resumeFailed)
				await teardown(sendLeave: false)
			case .message(let message): await handle(message)
			}
			if !phase.isActive { return }
		}
	}

	private func handle(_ message: ServerMessage) async {
		switch message {
		case .roomJoined:
			dispatch(.roomJoined)
			await beginMedia()
		case .answer(let description):
			do { try await peer?.setRemoteAnswer(description) } catch { await fail(error) }
		case .ice(let candidate):
			peer?.addRemoteCandidate(candidate)
		case .peerDisconnected:
			dispatch(.peerDisconnected)
		case .peerResumed:
			dispatch(.peerResumed)
			signalingRestored()
		case .restartIce:
			// Sin señalizacion no se puede re-ofrecer; tras reanudar se recupera sola.
			guard engine != nil, !isReconnecting else { return }
			dispatch(.mediaDisconnected)
			do { try await offerNewPeer() } catch { await fail(error) }
		case .peerLeft:
			dispatch(.peerLeft)
			await teardown(sendLeave: false)
		case .error(let code, let text):
			dispatch(.serverError(code, message: text))
			await teardown(sendLeave: false)
		default: break
		}
	}

	// MARK: Medios

	private func beginMedia() async {
		do {
			let native = nativePixelSize()
			let canvas = settings.resolution.canvasSize(nativeWidth: native.width, nativeHeight: native.height)
			let engine = MediaEngine(settings: settings, canvasWidth: canvas.width, canvasHeight: canvas.height)
			self.engine = engine
			if let syntheticMediaSource {
				syntheticMediaSource(engine)
			} else {
				let capture = ScreenCapture(engine: engine, mode: settings.mode) { [weak self] error in
					Task { @MainActor in await self?.captureStopped(error) }
				}
				self.capture = capture
				try await capture.start(filter: try await currentFilter())
			}
			// Antes que la oferta (como el web): la tele lo guarda y lo aplica al
			// tener receptores. 0 = por defecto, y borra el de una sesion anterior.
			try? await client?.send(.setJitterTarget(ms: Self.jitterTarget(for: settings.mode)))
			try await offerNewPeer()
			startStatsLoop()
		} catch {
			await fail(error)
		}
	}

	/// Modo pelicula: ~400 ms de colchon contra los bailes del Wi-Fi.
	static func jitterTarget(for mode: CaptureMode) -> Int { mode == .movie ? 400 : 0 }

	private func offerNewPeer() async throws {
		guard let engine, let client else { return }
		recoveryTask?.cancel()
		recoveryTask = nil
		peer?.close()
		offerSent = false
		pendingCandidates = []
		let newPeer = try engine.makePeer(
			onCandidate: { [weak self] candidate in
				Task { @MainActor in await self?.localCandidate(candidate) }
			},
			onConnectionChange: { [weak self] state in
				Task { @MainActor in self?.iceStateChanged(state) }
			})
		peer = newPeer
		let offer = try await newPeer.createOffer()
		try await client.send(.offer(offer))
		offerSent = true
		// Los candidates salen DESPUES de la oferta: la tele descarta un ice
		// que llega sin PeerConnection.
		for candidate in pendingCandidates.drain() { try? await client.send(.ice(candidate)) }
	}

	private func localCandidate(_ candidate: ICECandidate) async {
		guard offerSent, let client else {
			pendingCandidates.append(candidate)
			return
		}
		try? await client.send(.ice(candidate))
	}

	// Misma politica que apps/web/src/lib/iceRecovery.ts: 3 s de gracia
	// ante "disconnected", ICE restart sobre la misma PeerConnection cada
	// 10 s hasta 3 veces y, como ultimo recurso, reconstruir la conexion.
	private static let graceSeconds = 3.0
	private static let retrySeconds = 10.0
	private static let maxIceRestarts = 3

	/// La señalizacion volvio (la nuestra o la de la tele): una oferta de ICE
	/// restart enviada mientras estaba caida se perdio, asi que si la conexion
	/// sigue mal se repite ya (misma politica que `signalingRestored` del web).
	private func signalingRestored() {
		guard lastIceState != .connected, peer != nil else { return }
		recoveryTask?.cancel()
		recoveryTask = Task { [weak self] in await self?.recover(immediate: true) }
	}

	private func iceStateChanged(_ state: IceState) {
		lastIceState = state
		switch state {
		case .connected:
			recoveryTask?.cancel()
			recoveryTask = nil
			if case .negotiating = phase { dispatch(.mediaConnected) }
			peer?.updateBitrate(settings.maxBitrate)
		case .disconnected, .failed:
			if case .sharing = phase { dispatch(.mediaDisconnected) }
			guard recoveryTask == nil, phase.isActive else { return }
			let immediate = state == .failed
			recoveryTask = Task { [weak self] in await self?.recover(immediate: immediate) }
		}
	}

	private func recover(immediate: Bool) async {
		if !immediate { try? await Task.sleep(for: .seconds(Self.graceSeconds)) }
		for _ in 0..<Self.maxIceRestarts {
			if Task.isCancelled { return }
			// Un fallo al enviar (señalizacion caida) cuenta como intento perdido.
			if let peer, let client {
				do { try await client.send(.offer(try await peer.createRestartOffer())) } catch {}
			}
			try? await Task.sleep(for: .seconds(Self.retrySeconds))
		}
		if Task.isCancelled { return }
		recoveryTask = nil
		do { try await offerNewPeer() } catch { await fail(error) }
	}

	private func startStatsLoop() {
		statsTask?.cancel()
		statsTask = Task { [weak self] in
			while !Task.isCancelled {
				try? await Task.sleep(for: .seconds(1))
				guard let self, let peer = self.peer else { continue }
				let snapshot = await peer.stats()
				if Task.isCancelled { return }
				self.stats = snapshot
			}
		}
	}

	private func captureStopped(_ error: Error) async {
		guard phase.isActive else { return }
		// Si desaparece la pantalla virtual o compartida, se vuelve a la
		// principal sin cortar la sesion.
		source = .display(CGMainDisplayID())
		do {
			pickedFilter = nil
			try await capture?.start(filter: try await currentFilter())
		} catch {
			await fail(error)
		}
	}

	private func fail(_ error: Error) async {
		dispatch(.mediaFailed(error.localizedDescription))
		await teardown(sendLeave: true)
	}

	private func teardown(sendLeave: Bool) async {
		recoveryTask?.cancel()
		recoveryTask = nil
		statsTask?.cancel()
		statsTask = nil
		peer?.close()
		peer = nil
		let capture = self.capture
		self.capture = nil
		await capture?.stop()
		engine = nil
		stats = StreamStats()
		let client = self.client
		self.client = nil
		if sendLeave { try? await client?.send(.leave) }
		await client?.close()
		runTask?.cancel()
		runTask = nil
	}

	// MARK: Fuente

	private func nativePixelSize() -> (width: Int, height: Int) {
		switch source {
		case .display(let id): return ShareableDisplays.pixelSize(of: id)
		case .extraScreen:
			return virtualDisplay.map { ShareableDisplays.pixelSize(of: $0.displayID) } ?? (1920, 1080)
		case .picked: return ShareableDisplays.pixelSize(of: CGMainDisplayID())
		}
	}

	private func currentFilter() async throws -> SCContentFilter {
		switch source {
		case .display(let id): return try await ShareableDisplays.filter(for: id)
		case .extraScreen:
			guard let virtualDisplay else { return try await ShareableDisplays.filter(for: CGMainDisplayID()) }
			return try await ShareableDisplays.filter(for: virtualDisplay.displayID, retries: 10)
		case .picked:
			if let pickedFilter { return pickedFilter }
			return try await ShareableDisplays.filter(for: CGMainDisplayID())
		}
	}

	/// Cambia lo compartido SIN reconectar ni cambiar el tamaño de salida.
	public func share(_ newSource: ShareSource) {
		guard newSource != .extraScreen || virtualDisplay != nil else { return }
		source = newSource
		if newSource != .picked { pickedFilter = nil }
		applySourceToCapture()
	}

	private func applySourceToCapture() {
		guard let capture, case .sharing = phase else { return }
		Task {
			do { try await capture.update(filter: try await currentFilter()) } catch {
				notice = .shareFailed(error.localizedDescription)
			}
		}
	}

	public func chooseWindowOrApp() {
		ContentPicker.shared.present { [weak self] filter in
			guard let self else { return }
			self.pickedFilter = filter
			self.source = .picked
			self.applySourceToCapture()
		}
	}

	/// Activa o desactiva la pantalla virtual ("la tele como monitor extra").
	public func setExtraScreen(_ enabled: Bool) {
		notice = nil
		if enabled {
			guard virtualDisplay == nil else { return }
			guard VirtualDisplay.isSupported else {
				notice = .virtualDisplayUnavailable
				return
			}
			let canvas = settings.resolution.canvasSize(nativeWidth: 2560, nativeHeight: 1440)
			let config = VirtualDisplayConfig(
				width: canvas.width, height: canvas.height, refreshRate: 60, hiDPI: false, name: "kagami")
			do {
				virtualDisplay = try VirtualDisplay(config: config)
				refreshDisplays()
				share(.extraScreen)
			} catch VirtualDisplayError.unsupported {
				notice = .virtualDisplayUnavailable
			} catch {
				notice = .virtualDisplayFailed(String(describing: error))
			}
		} else {
			guard virtualDisplay != nil else { return }
			// Primero se deja de capturarla, luego se libera (la quita macOS).
			if source == .extraScreen { share(.display(CGMainDisplayID())) }
			let release = virtualDisplay
			virtualDisplay = nil
			_ = release
			refreshDisplays()
		}
	}

	// MARK: Ajustes en vivo

	// Resolucion y codec quedan fijos durante la sesion (renegociarlos
	// congela la tele); bitrate, modo y audio se aplican al vuelo.
	private func applyLiveSettings(old: QualitySettings) {
		peer?.updateBitrate(settings.maxBitrate)
		if settings.mode != old.mode {
			Task { await capture?.setMode(settings.mode) }
			let jitter = Self.jitterTarget(for: settings.mode)
			if phase.isActive { Task { try? await client?.send(.setJitterTarget(ms: jitter)) } }
		}
		if settings.includeSystemAudio != old.includeSystemAudio, case .sharing = phase {
			engine?.setSystemAudio(enabled: settings.includeSystemAudio)
		}
	}

	/// Resolucion y codec no se cambian con la sesion en marcha.
	public var canChangeSessionFixedSettings: Bool { !phase.isActive }
}

extension Array {
	fileprivate mutating func drain() -> [Element] {
		defer { removeAll() }
		return self
	}
}
