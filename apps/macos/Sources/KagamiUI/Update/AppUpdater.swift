import AppKit
import KagamiCore
import KagamiMedia
import Observation

/// Opciones de depuracion para probar el relevo sin publicar nada:
/// `--self-update` instala sin preguntar lo que devuelva la API real;
/// `--self-update-dmg <ruta> <version> [sha256]` usa un DMG local en lugar de la API.
struct UpdateDebugOptions {
	var autoInstall = false
	var localRelease: AvailableUpdate?

	init(arguments: [String]) {
		autoInstall = arguments.contains("--self-update") || arguments.contains("--self-update-dmg")
		if let index = arguments.firstIndex(of: "--self-update-dmg"), arguments.count > index + 2,
			let version = SemanticVersion(arguments[index + 2])
		{
			let sha = arguments.count > index + 3 ? arguments[index + 3] : nil
			localRelease = AvailableUpdate(version: version, dmgURL: URL(fileURLWithPath: arguments[index + 1]), sha256: sha)
		}
	}
}

/// Estado y flujo de la actualizacion automatica: comprobar, descargar, verificar
/// y relevar el bundle. Nada se instala sin que el usuario lo pida.
@MainActor
@Observable
public final class AppUpdater {
	public enum State: Equatable {
		case idle
		case checking
		case upToDate
		case downloading(Double)
		case verifying
		case installing
		case failed(UpdateFailure)
	}

	public private(set) var state: State = .idle
	public private(set) var available: AvailableUpdate?
	public let currentVersion: SemanticVersion?

	private let session: SenderSession
	private let bundle: URL
	private let debug: UpdateDebugOptions
	private var checkTask: Task<Void, Never>?
	private var installTask: Task<Void, Never>?
	private var periodicTask: Task<Void, Never>?

	public init(session: SenderSession, bundle: Bundle = .main, arguments: [String] = CommandLine.arguments) {
		self.session = session
		self.bundle = bundle.bundleURL
		debug = UpdateDebugOptions(arguments: arguments)
		let text = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
		currentVersion = text.flatMap(SemanticVersion.init)
	}

	/// Sin Info.plist con version (p. ej. `swift run`) no hay nada que reemplazar.
	public var isSupported: Bool { currentVersion != nil && bundle.pathExtension == "app" }

	public var isBusy: Bool {
		switch state {
		case .checking, .downloading, .verifying, .installing: true
		default: false
		}
	}

	// MARK: Comprobacion

	/// Comprobacion al arrancar y despues cada 24 h, sin avisos.
	public func startPeriodicChecks() {
		guard isSupported, periodicTask == nil else { return }
		periodicTask = Task { [weak self] in
			try? await Task.sleep(for: .seconds(5))
			while !Task.isCancelled {
				await self?.performCheck()
				if self?.debug.autoInstall == true, self?.available != nil { self?.install() }
				try? await Task.sleep(for: .seconds(24 * 3600))
			}
		}
	}

	/// Comprobacion pedida por el usuario; devuelve cuando termina.
	public func checkNow() async {
		guard isSupported, !isBusy else { return }
		await performCheck()
	}

	private func performCheck() async {
		guard let currentVersion, !isBusy else { return }
		state = .checking
		do {
			let update = try await fetchLatest(current: currentVersion)
			available = update
			state = .upToDate
			log("check: current \(currentVersion), available \(update?.version.description ?? "none")")
		} catch {
			// Sin red o API caida: es solo "no se pudo comprobar"; lo ya conocido se conserva.
			state = .failed(.checkFailed)
			log("check failed: \(error)")
		}
	}

	private func fetchLatest(current: SemanticVersion) async throws -> AvailableUpdate? {
		if let local = debug.localRelease { return local.version > current ? local : nil }
		var request = URLRequest(url: UpdateCheck.releasesURL, timeoutInterval: 20)
		request.setValue(UpdateCheck.userAgent(version: current), forHTTPHeaderField: "User-Agent")
		request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
		let (data, response) = try await URLSession.shared.data(for: request)
		guard let http = response as? HTTPURLResponse, http.statusCode == 200 else { throw URLError(.badServerResponse) }
		return UpdateCheck.latestUpdate(in: try UpdateCheck.decodeReleases(data), current: current)
	}

	// MARK: Instalacion

	public func install() {
		guard isSupported, !isBusy, let update = available, let currentVersion else { return }
		state = .downloading(0)
		let installer = UpdateInstaller(currentVersion: currentVersion, bundleIdentifier: Bundle.main.bundleIdentifier ?? "es.kagami.mac", currentBundle: bundle)
		installTask = Task { [weak self] in
			do {
				let staged = try await installer.stage(
					update,
					progress: { fraction in Task { @MainActor in self?.setProgress(fraction) } },
					phase: { _ in Task { @MainActor in self?.setVerifying() } })
				await self?.finishInstall(staged)
			} catch let failure as UpdateFailure {
				self?.fail(failure)
			} catch {
				self?.fail(.installFailed(error.localizedDescription))
			}
		}
	}

	private func setProgress(_ fraction: Double) {
		if case .downloading = state { state = .downloading(fraction) }
	}

	private func setVerifying() {
		if case .downloading = state { state = .verifying }
	}

	private func fail(_ failure: UpdateFailure) {
		state = .failed(failure)
		log("update failed: \(failure)")
	}

	private func finishInstall(_ staged: StagedUpdate) async {
		if session.phase.isActive, !debug.autoInstall, !confirmEndSharing() {
			staged.discard()
			state = .idle
			return
		}
		state = .installing
		do {
			try BundleSwap.launch(staged: staged, target: bundle, parentPID: ProcessInfo.processInfo.processIdentifier)
		} catch {
			staged.discard()
			fail(.installFailed(error.localizedDescription))
			return
		}
		log("swap helper launched, terminating")
		// Pasa por applicationShouldTerminate, que cierra la sesion con `leave`. Se
		// pide desde el run loop y no desde este Task: `terminate` anida un bucle de
		// eventos y, dentro de un trabajo del MainActor, la Task de `shutdown` no llegaria a ejecutarse.
		NSApp.perform(#selector(NSApplication.terminate(_:)), with: nil, afterDelay: 0)
	}

	private func confirmEndSharing() -> Bool {
		let alert = NSAlert()
		alert.messageText = String(localized: "Install the update now?")
		alert.informativeText = String(localized: "Sharing to the TV will stop and kagami will restart.")
		alert.addButton(withTitle: String(localized: "Install and restart"))
		alert.addButton(withTitle: String(localized: "Cancel"))
		NSApp.activate(ignoringOtherApps: true)
		return alert.runModal() == .alertFirstButtonReturn
	}

	/// Resultado de una comprobacion manual desde el menu, como alerta.
	public func presentManualResult() {
		let alert = NSAlert()
		switch state {
		case .upToDate where available != nil:
			guard let update = available else { return }
			alert.messageText = String(localized: "kagami \(update.version.description) is available")
			alert.informativeText = String(localized: "You have version \(currentVersion?.description ?? "?").")
			alert.addButton(withTitle: String(localized: "Update"))
			alert.addButton(withTitle: String(localized: "Later"))
			NSApp.activate(ignoringOtherApps: true)
			if alert.runModal() == .alertFirstButtonReturn { install() }
			return
		case .upToDate:
			alert.messageText = String(localized: "kagami is up to date")
			alert.informativeText = String(localized: "Version \(currentVersion?.description ?? "?")")
		case .failed(let failure):
			alert.messageText = String(localized: "Update failed")
			alert.informativeText = UpdateText.failure(failure)
		default: return
		}
		alert.addButton(withTitle: String(localized: "OK"))
		NSApp.activate(ignoringOtherApps: true)
		alert.runModal()
	}

	private func log(_ message: String) {
		if debug.autoInstall { NSLog("[kagami-update] %@", message) }
	}
}
