import CryptoKit
import Foundation
import KagamiCore
import Security

public enum UpdateFailure: Error, Equatable {
	case checkFailed
	case downloadFailed
	case checksumMismatch
	case mountFailed
	case verificationFailed(String)
	case notWritable(String)
	case installFailed(String)
}

/// Un `kagami.app` verificado y copiado junto al bundle actual, listo para el cambio.
struct StagedUpdate: Sendable {
	/// Directorio oculto junto al bundle (mismo volumen: el cambio es un `mv`).
	let directory: URL
	var app: URL { directory.appendingPathComponent("kagami.app") }

	func discard() { try? FileManager.default.removeItem(at: directory) }
}

enum Shell {
	static let lsregister = "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"

	@discardableResult
	static func run(_ path: String, _ arguments: [String]) async throws -> (status: Int32, output: String) {
		try await withCheckedThrowingContinuation { continuation in
			let process = Process()
			process.executableURL = URL(fileURLWithPath: path)
			process.arguments = arguments
			let pipe = Pipe()
			process.standardOutput = pipe
			process.standardError = pipe
			process.terminationHandler = { finished in
				let data = pipe.fileHandleForReading.readDataToEndOfFile()
				continuation.resume(returning: (finished.terminationStatus, String(decoding: data, as: UTF8.self)))
			}
			do { try process.run() } catch { continuation.resume(throwing: error) }
		}
	}

	/// `lsregister -u` evita que LaunchServices acumule entradas fantasma de
	/// bundles temporales en el lanzador de apps.
	static func unregister(_ url: URL) async {
		_ = try? await run(lsregister, ["-u", url.path])
	}
}

/// Descarga a un fichero con progreso; sirve tambien para `file://` (tests).
private final class FileDownloader: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
	private let destination: URL
	private let progress: @Sendable (Double) -> Void
	private var continuation: CheckedContinuation<Void, Error>?
	private var moveError: Error?

	init(destination: URL, progress: @escaping @Sendable (Double) -> Void) {
		self.destination = destination
		self.progress = progress
	}

	func download(_ request: URLRequest) async throws {
		let session = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: nil)
		defer { session.finishTasksAndInvalidate() }
		try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
			self.continuation = continuation
			session.downloadTask(with: request).resume()
		}
	}

	func urlSession(
		_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData _: Int64, totalBytesWritten written: Int64,
		totalBytesExpectedToWrite expected: Int64
	) {
		if expected > 0 { progress(min(1, Double(written) / Double(expected))) }
	}

	// El fichero temporal se borra al volver de este metodo: hay que moverlo aqui.
	func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
		do {
			if let http = downloadTask.response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
				throw URLError(.badServerResponse)
			}
			try? FileManager.default.removeItem(at: destination)
			try FileManager.default.moveItem(at: location, to: destination)
		} catch {
			moveError = error
		}
	}

	func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
		let continuation = continuation
		self.continuation = nil
		if let failure = error ?? moveError { continuation?.resume(throwing: failure) } else { continuation?.resume() }
	}
}

/// Descarga, verifica y deja preparada una actualizacion. No toca el bundle en uso.
struct UpdateInstaller: Sendable {
	let currentVersion: SemanticVersion
	let bundleIdentifier: String
	let currentBundle: URL

	func stage(
		_ update: AvailableUpdate, progress: @escaping @Sendable (Double) -> Void,
		phase: @escaping @Sendable (_ verifying: Bool) -> Void
	) async throws -> StagedUpdate {
		let requirement: SecRequirement
		do { requirement = try UpdateVerifier.runningAppRequirement() } catch let error as UpdateVerificationError {
			throw UpdateFailure.verificationFailed(Self.describe(error))
		}
		let fm = FileManager.default
		let parent = currentBundle.deletingLastPathComponent()
		guard fm.isWritableFile(atPath: parent.path), fm.isWritableFile(atPath: currentBundle.path) else {
			throw UpdateFailure.notWritable(parent.path)
		}

		let work = fm.temporaryDirectory.appendingPathComponent("kagami-update-\(UUID().uuidString)")
		try fm.createDirectory(at: work, withIntermediateDirectories: true)
		defer { try? fm.removeItem(at: work) }
		let dmg = work.appendingPathComponent("update.dmg")

		var request = URLRequest(url: update.dmgURL)
		request.setValue(UpdateCheck.userAgent(version: currentVersion), forHTTPHeaderField: "User-Agent")
		do {
			try await FileDownloader(destination: dmg, progress: progress).download(request)
		} catch {
			throw UpdateFailure.downloadFailed
		}

		phase(true)
		if let expected = update.sha256, try Self.sha256(of: dmg) != expected { throw UpdateFailure.checksumMismatch }

		let mountPoint = work.appendingPathComponent("mnt")
		try fm.createDirectory(at: mountPoint, withIntermediateDirectories: true)
		let attach = try? await Shell.run(
			"/usr/bin/hdiutil", ["attach", "-nobrowse", "-readonly", "-noautoopen", "-mountpoint", mountPoint.path, dmg.path])
		guard attach?.status == 0 else { throw UpdateFailure.mountFailed }

		let stage = StagedUpdate(directory: parent.appendingPathComponent(".kagami-update-\(UUID().uuidString)"))
		var staged = false
		defer { if !staged { stage.discard() } }
		let mountedApp = mountPoint.appendingPathComponent("kagami.app")
		do {
			do {
				try UpdateVerifier.verify(
					app: mountedApp, requirement: requirement, bundleIdentifier: bundleIdentifier, version: update.version.description)
				try fm.createDirectory(at: stage.directory, withIntermediateDirectories: false)
				let copy = try await Shell.run("/usr/bin/ditto", ["--noextattr", "--noqtn", mountedApp.path, stage.app.path])
				guard copy.status == 0 else { throw UpdateFailure.installFailed(copy.output) }
			} catch {
				await Self.detach(mountPoint, unregistering: mountedApp)
				throw error
			}
			await Self.detach(mountPoint, unregistering: mountedApp)
			// La copia es la que se instala: se vuelve a verificar tras salir del DMG.
			try UpdateVerifier.verify(
				app: stage.app, requirement: requirement, bundleIdentifier: bundleIdentifier, version: update.version.description)
		} catch let error as UpdateVerificationError {
			throw UpdateFailure.verificationFailed(Self.describe(error))
		}
		await Shell.unregister(stage.app)
		staged = true
		return stage
	}

	static func sha256(of file: URL) throws -> String {
		let handle = try FileHandle(forReadingFrom: file)
		defer { try? handle.close() }
		var hasher = SHA256()
		while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
		return hasher.finalize().map { String(format: "%02x", $0) }.joined()
	}

	/// `hdiutil detach` falla si Spotlight o similares aun tienen ficheros abiertos:
	/// se reintenta y, como ultimo recurso, se fuerza.
	private static func detach(_ mountPoint: URL, unregistering app: URL) async {
		await Shell.unregister(app)
		for attempt in 0..<4 {
			let result = try? await Shell.run("/usr/bin/hdiutil", ["detach", mountPoint.path] + (attempt == 3 ? ["-force"] : []))
			if result?.status == 0 { return }
			try? await Task.sleep(for: .milliseconds(500))
		}
	}

	private static func describe(_ error: UpdateVerificationError) -> String {
		switch error {
		case .unreadable: "unreadable bundle"
		case .signature(let status): UpdateVerifier.describe(status)
		case .identifierMismatch(let id): "bundle identifier \(id ?? "missing")"
		case .versionMismatch(let version): "version \(version ?? "missing")"
		case .runningAppUnsigned(let status): "running app: \(UpdateVerifier.describe(status))"
		}
	}
}

/// Relevo del bundle: un script de shell separado, porque la app no puede
/// reemplazarse a si misma mientras se ejecuta.
enum BundleSwap {
	static let script = """
		#!/bin/sh
		# $1 pid de la app, $2 directorio de staging, $3 bundle de destino
		PID="$1"; STAGE_DIR="$2"; TARGET="$3"
		STAGED="$STAGE_DIR/kagami.app"
		LSREGISTER="\(Shell.lsregister)"
		BACKUP="$TARGET.old-$$"
		cleanup() {
			"$LSREGISTER" -u "$STAGED" >/dev/null 2>&1
			case "$(basename "$STAGE_DIR")" in .kagami-update-*) rm -rf "$STAGE_DIR" ;; esac
			rm -f "$0"
		}
		i=0
		while kill -0 "$PID" 2>/dev/null; do
			i=$((i + 1))
			if [ "$i" -gt 300 ]; then cleanup; exit 1; fi
			sleep 0.2
		done
		if mv "$TARGET" "$BACKUP"; then
			if mv "$STAGED" "$TARGET"; then
				"$LSREGISTER" -u "$BACKUP" >/dev/null 2>&1
				rm -rf "$BACKUP"
			else
				mv "$BACKUP" "$TARGET"
			fi
		fi
		if xattr -p com.apple.quarantine "$TARGET" >/dev/null 2>&1; then
			xattr -dr com.apple.quarantine "$TARGET"
		fi
		cleanup
		/usr/bin/open "$TARGET"
		"""

	/// Lanza el relevo desacoplado; el llamador debe terminar la app a continuacion.
	static func launch(staged: StagedUpdate, target: URL, parentPID: Int32) throws {
		let scriptURL = FileManager.default.temporaryDirectory.appendingPathComponent("kagami-swap-\(UUID().uuidString).sh")
		try script.write(to: scriptURL, atomically: true, encoding: .utf8)
		let process = Process()
		process.executableURL = URL(fileURLWithPath: "/bin/sh")
		process.arguments = [scriptURL.path, String(parentPID), staged.directory.path, target.path]
		process.standardInput = FileHandle.nullDevice
		process.standardOutput = FileHandle.nullDevice
		process.standardError = FileHandle.nullDevice
		try process.run()
	}
}
