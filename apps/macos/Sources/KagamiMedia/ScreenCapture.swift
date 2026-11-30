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
	let injector: VideoFrameInjector
	let audioDevice: KGMSystemAudioDevice
	let onStop: @Sendable (Error) -> Void

	init(
		injector: VideoFrameInjector, audioDevice: KGMSystemAudioDevice,
		onStop: @escaping @Sendable (Error) -> Void
	) {
		self.injector = injector
		self.audioDevice = audioDevice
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
		injector.push(pixelBuffer, timestampNs: Int64(seconds * 1_000_000_000))
	}

	// SCK entrega Float32 no intercalado a 48 kHz (lo pedido en la
	// configuracion); libwebrtc quiere Int16 intercalado.
	private func handleAudio(_ sampleBuffer: CMSampleBuffer) {
		guard !audioDevice.muted,
			let description = sampleBuffer.formatDescription?.audioStreamBasicDescription
		else { return }
		let frames = sampleBuffer.numSamples
		guard frames > 0 else { return }
		let channels = Int(description.mChannelsPerFrame)
		let isFloat = description.mFormatFlags & kAudioFormatFlagIsFloat != 0
		let isNonInterleaved = description.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
		var out = [Int16](repeating: 0, count: frames * 2)

		try? sampleBuffer.withAudioBufferList { list, _ in
			let buffers = list
			func sample(_ channel: Int, _ frame: Int) -> Float {
				let bufferIndex = isNonInterleaved ? min(channel, buffers.count - 1) : 0
				let stride = isNonInterleaved ? 1 : channels
				let offset = frame * stride + (isNonInterleaved ? 0 : min(channel, channels - 1))
				guard let data = buffers[bufferIndex].mData else { return 0 }
				if isFloat {
					return data.assumingMemoryBound(to: Float.self)[offset]
				} else {
					return Float(data.assumingMemoryBound(to: Int16.self)[offset]) / 32768
				}
			}
			for frame in 0..<frames {
				for channel in 0..<2 {
					let value = max(-1, min(1, sample(channel, frame)))
					out[frame * 2 + channel] = Int16(value * 32767)
				}
			}
		}
		out.withUnsafeBufferPointer { pointer in
			audioDevice.pushInterleavedInt16(pointer.baseAddress!, frameCount: UInt(frames), channels: 2)
		}
	}
}

/// SCStream con salida de tamaño FIJO: cambiar de fuente solo cambia el
/// filtro (updateContentFilter); la fuente se escala dentro del lienzo con
/// bandas negras, nunca se renegocia la resolucion.
@MainActor
public final class ScreenCapture {
	private var stream: SCStream?
	private let output: StreamOutput
	private let canvasWidth: Int
	private let canvasHeight: Int
	private var mode: CaptureMode
	private let queue = DispatchQueue(label: "es.kagami.mac.capture", qos: .userInteractive)
	// backgroundColor es unowned(unsafe): el CGColor tiene que vivir aparte.
	private static let black = CGColor(gray: 0, alpha: 1)

	public init(
		engine: MediaEngine, mode: CaptureMode, onStopped: @escaping @Sendable (Error) -> Void
	) {
		canvasWidth = engine.canvasWidth
		canvasHeight = engine.canvasHeight
		self.mode = mode
		output = StreamOutput(injector: engine.injector, audioDevice: engine.audioDevice, onStop: onStopped)
	}

	public var isRunning: Bool { stream != nil }

	private func makeConfiguration() -> SCStreamConfiguration {
		let configuration = SCStreamConfiguration()
		configuration.width = canvasWidth
		configuration.height = canvasHeight
		configuration.scalesToFit = true
		configuration.preservesAspectRatio = true
		configuration.backgroundColor = Self.black
		configuration.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(mode.framesPerSecond))
		// NV12: entra tal cual al encoder de VideoToolbox, sin conversion.
		configuration.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
		// Con sRGB el YCbCr sale en BT.709, lo que espera la tele.
		configuration.colorSpaceName = CGColorSpace.sRGB
		configuration.showsCursor = mode.showsCursor
		configuration.queueDepth = 5
		configuration.capturesAudio = true
		configuration.excludesCurrentProcessAudio = true
		configuration.sampleRate = 48000
		configuration.channelCount = 2
		return configuration
	}

	public func start(filter: SCContentFilter) async throws {
		await stop()
		let stream = SCStream(filter: filter, configuration: makeConfiguration(), delegate: output)
		try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: queue)
		try stream.addStreamOutput(output, type: .audio, sampleHandlerQueue: queue)
		try await stream.startCapture()
		self.stream = stream
	}

	/// Cambio de fuente en vivo: mismo stream, mismo tamaño de salida.
	public func update(filter: SCContentFilter) async throws {
		guard let stream else { return try await start(filter: filter) }
		try await stream.updateContentFilter(filter)
	}

	public func setMode(_ newMode: CaptureMode) async {
		mode = newMode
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
