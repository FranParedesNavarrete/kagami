import AppKit
import CoreMedia
import Foundation
import KagamiAudioBridge
import KagamiCore
@preconcurrency import ScreenCaptureKit

public enum CaptureError: Error, LocalizedError {
	case displayNotFound(CGDirectDisplayID)

	public var errorDescription: String? {
		switch self {
		case .displayNotFound(let id): "Display \(id) is not available for capture."
		}
	}
}

/// Recibe frames y audio de SCStream en la cola de captura.
private final class StreamOutput: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
	let sink: MediaSink
	let onStop: @Sendable (Error) -> Void
	private var converter: PCMConverter?

	init(sink: MediaSink, onStop: @escaping @Sendable (Error) -> Void) {
		self.sink = sink
		self.onStop = onStop
	}

	func stream(_ stream: SCStream, didStopWithError error: Error) { onStop(error) }

	func stream(
		_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType
	) {
		guard sampleBuffer.isValid else { return }
		switch type {
		case .screen: handleVideo(sampleBuffer)
		case .audio: handleAudio(sampleBuffer)
		default: break
		}
	}

	private func handleVideo(_ sampleBuffer: CMSampleBuffer) {
		// SCK emite tambien buffers "idle"/"blank" sin imagen: solo .complete.
		guard
			let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
				as? [[SCStreamFrameInfo: Any]],
			let raw = attachments.first?[.status] as? Int,
			SCFrameStatus(rawValue: raw) == .complete,
			let pixelBuffer = sampleBuffer.imageBuffer
		else { return }
		let seconds = CMTimeGetSeconds(sampleBuffer.presentationTimeStamp)
		sink.pushVideo(pixelBuffer, timestampNs: Int64(seconds * 1_000_000_000))
	}

	// El formato se lee del AudioStreamBasicDescription real de cada buffer:
	// SCK entrega Float32 NO intercalado (un plano por canal) y libwebrtc quiere
	// Int16 intercalado a 48 kHz; el conversor tambien remuestrea y pasa mono
	// o multicanal a estereo si algun dia llega otra cosa.
	private func handleAudio(_ sampleBuffer: CMSampleBuffer) {
		guard sink.systemAudioEnabled,
			let description = sampleBuffer.formatDescription?.audioStreamBasicDescription
		else { return }
		let layout = PCMLayout(description)
		if converter?.layout != layout { converter = PCMConverter(layout: layout) }
		var pcm: [Int16] = []
		try? sampleBuffer.withAudioBufferList { list, _ in
			pcm = converter?.convert(list) ?? []
		}
		sink.pushAudio(pcm)
	}
}

/// SCStream con salida de tamaño FIJO: cambiar de fuente solo cambia el
/// filtro (updateContentFilter); la fuente se coloca dentro del lienzo segun
/// el modo de aspecto, con bandas negras donde sobre. El tamaño de salida solo
/// cambia al renegociar con una PeerConnection nueva (`reconfigure`).
@MainActor
public final class ScreenCapture {
	private var stream: SCStream?
	private let output: StreamOutput
	private var canvasWidth: Int
	private var canvasHeight: Int
	private var mode: CaptureMode
	private var aspect: AspectMode
	private var showsCursor: Bool
	private var filter: SCContentFilter?
	private let queue = DispatchQueue(label: "es.kagami.mac.capture", qos: .userInteractive)
	// backgroundColor es unowned(unsafe): el CGColor tiene que vivir aparte.
	private static let black = CGColor(gray: 0, alpha: 1)

	public init(
		sink: MediaSink, canvasWidth: Int, canvasHeight: Int, mode: CaptureMode, aspect: AspectMode,
		showsCursor: Bool, onStopped: @escaping @Sendable (Error) -> Void
	) {
		self.canvasWidth = canvasWidth
		self.canvasHeight = canvasHeight
		self.mode = mode
		self.aspect = aspect
		self.showsCursor = showsCursor
		output = StreamOutput(sink: sink, onStop: onStopped)
	}

	public var isRunning: Bool { stream != nil }

	func makeConfiguration() -> SCStreamConfiguration {
		let configuration = SCStreamConfiguration()
		configuration.width = canvasWidth
		configuration.height = canvasHeight
		configuration.scalesToFit = true
		configuration.backgroundColor = Self.black
		configuration.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(mode.framesPerSecond))
		// NV12: entra tal cual al encoder de VideoToolbox, sin conversion.
		configuration.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
		// Con sRGB el YCbCr sale en BT.709, lo que espera la tele.
		configuration.colorSpaceName = CGColorSpace.sRGB
		configuration.showsCursor = showsCursor
		configuration.queueDepth = 5
		configuration.capturesAudio = true
		configuration.excludesCurrentProcessAudio = true
		configuration.sampleRate = 48000
		configuration.channelCount = 2
		applyAspect(to: configuration)
		return configuration
	}

	// Reencuadre en el origen (ver AspectGeometry): sourceRect recorta la
	// fuente y destinationRect la coloca en el lienzo. Con auto se deja el
	// comportamiento por defecto de SCK (contain), que ya estaba verificado.
	private func applyAspect(to configuration: SCStreamConfiguration) {
		guard aspect != .auto, let size = filter?.contentRect.size, size.width > 0, size.height > 0 else {
			configuration.preservesAspectRatio = true
			return
		}
		let layout = AspectGeometry.layout(
			mode: aspect, canvas: CGSize(width: canvasWidth, height: canvasHeight), source: size)
		configuration.preservesAspectRatio = false
		configuration.sourceRect = layout.sourceRect
		configuration.destinationRect = layout.destinationRect
	}

	public func start(filter: SCContentFilter) async throws {
		await stop()
		self.filter = filter
		let stream = SCStream(filter: filter, configuration: makeConfiguration(), delegate: output)
		try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: queue)
		try stream.addStreamOutput(output, type: .audio, sampleHandlerQueue: queue)
		try await stream.startCapture()
		self.stream = stream
	}

	/// Cambio de fuente en vivo: mismo stream, mismo tamaño de salida.
	public func update(filter: SCContentFilter) async throws {
		guard let stream else { return try await start(filter: filter) }
		self.filter = filter
		try await stream.updateContentFilter(filter)
		// El recorte depende del tamaño de la fuente nueva.
		if aspect != .auto { try await stream.updateConfiguration(makeConfiguration()) }
	}

	public func setMode(_ newMode: CaptureMode) async {
		mode = newMode
		try? await stream?.updateConfiguration(makeConfiguration())
	}

	public func setAspect(_ newAspect: AspectMode) async {
		aspect = newAspect
		try? await stream?.updateConfiguration(makeConfiguration())
	}

	public func setShowsCursor(_ shows: Bool) async {
		showsCursor = shows
		try? await stream?.updateConfiguration(makeConfiguration())
	}

	/// Nuevo tamaño de salida. Solo se llama junto con una PeerConnection
	/// nueva: cambiar el tamaño de un stream en curso congela la tele.
	public func reconfigure(canvasWidth: Int, canvasHeight: Int) async {
		self.canvasWidth = canvasWidth
		self.canvasHeight = canvasHeight
		try? await stream?.updateConfiguration(makeConfiguration())
	}

	public func stop() async {
		guard let stream else { return }
		self.stream = nil
		try? await stream.stopCapture()
	}
}

// MARK: - Contenido compartible

public enum ShareableDisplays {
	/// Tamaño en pixeles reales (no puntos) de una pantalla.
	public static func pixelSize(of displayID: CGDirectDisplayID) -> (width: Int, height: Int) {
		if let mode = CGDisplayCopyDisplayMode(displayID) {
			return (mode.pixelWidth, mode.pixelHeight)
		}
		return (CGDisplayPixelsWide(displayID), CGDisplayPixelsHigh(displayID))
	}

	/// Filtro de pantalla completa, sin las ventanas de la propia app.
	public static func filter(for displayID: CGDirectDisplayID, retries: Int = 1) async throws -> SCContentFilter {
		for attempt in 0..<max(1, retries) {
			let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
			if let display = content.displays.first(where: { $0.displayID == displayID }) {
				let ownBundle = Bundle.main.bundleIdentifier
				let own = content.applications.filter { $0.bundleIdentifier == ownBundle }
				return SCContentFilter(display: display, excludingApplications: own, exceptingWindows: [])
			}
			// Una pantalla virtual recien creada tarda en aparecer en SCK.
			if attempt < retries - 1 { try await Task.sleep(for: .milliseconds(400)) }
		}
		throw CaptureError.displayNotFound(displayID)
	}
}

// MARK: - Selector del sistema (ventana o app)

@MainActor
public final class ContentPicker: NSObject, SCContentSharingPickerObserver {
	public static let shared = ContentPicker()
	private var handler: (@MainActor (SCContentFilter) -> Void)?

	public func present(onPick: @escaping @MainActor (SCContentFilter) -> Void) {
		handler = onPick
		let picker = SCContentSharingPicker.shared
		picker.add(self)
		var configuration = SCContentSharingPickerConfiguration()
		configuration.allowedPickerModes = [.singleWindow, .singleApplication, .multipleWindows]
		picker.defaultConfiguration = configuration
		picker.isActive = true
		NSApp.activate(ignoringOtherApps: true)
		picker.present()
	}

	private func finish() {
		SCContentSharingPicker.shared.isActive = false
		SCContentSharingPicker.shared.remove(self)
	}

	public nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didCancelFor stream: SCStream?) {
		Task { @MainActor in self.finish() }
	}

	public nonisolated func contentSharingPicker(
		_ picker: SCContentSharingPicker, didUpdateWith filter: SCContentFilter, for stream: SCStream?
	) {
		nonisolated(unsafe) let filter = filter
		Task { @MainActor in
			self.handler?(filter)
			self.finish()
		}
	}

	public nonisolated func contentSharingPickerStartDidFailWithError(_ error: Error) {
		Task { @MainActor in self.finish() }
	}
}
