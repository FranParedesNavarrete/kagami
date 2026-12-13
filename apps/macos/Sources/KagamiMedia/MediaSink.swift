import CoreVideo
import Foundation
import KagamiAudioBridge

/// Destino estable de los frames y el audio capturados.
///
/// La captura (SCStream, dispositivo de entrada) vive toda la sesion, pero el
/// `MediaEngine` se recrea al cambiar resolucion o codec; el sink es lo unico
/// que conocen las fuentes y se reapunta al motor nuevo sin tocarlas.
public final class MediaSink: @unchecked Sendable {
	private let lock = NSLock()
	private var injector: VideoFrameInjector?
	private var device: KGMSystemAudioDevice?
	private var systemAudio = false

	public init() {}

	/// Solo diagnostico (selftest): copia de cada frame de video entregado.
	public var onVideoFrame: (@Sendable (CVPixelBuffer) -> Void)? {
		get { lock.withLock { frameObserver } }
		set { lock.withLock { frameObserver = newValue } }
	}
	private var frameObserver: (@Sendable (CVPixelBuffer) -> Void)?

	@MainActor
	public func bind(_ engine: MediaEngine) {
		lock.withLock {
			injector = engine.injector
			device = engine.audioDevice
		}
	}

	public func unbind() {
		lock.withLock {
			injector = nil
			device = nil
		}
	}

	/// Si el audio de ScreenCaptureKit se acepta (la fuente "System audio").
	/// SCK captura siempre; asi cambiar de fuente no reconfigura el stream.
	public var systemAudioEnabled: Bool {
		get { lock.withLock { systemAudio } }
		set { lock.withLock { systemAudio = newValue } }
	}

	public var audioDevice: KGMSystemAudioDevice? { lock.withLock { device } }

	public func pushVideo(_ pixelBuffer: CVPixelBuffer, timestampNs: Int64) {
		let (target, observer) = lock.withLock { (injector, frameObserver) }
		observer?(pixelBuffer)
		target?.push(pixelBuffer, timestampNs: timestampNs)
	}

	/// `samples` es Int16 estereo intercalado a 48 kHz.
	public func pushAudio(_ samples: [Int16]) {
		guard let device = lock.withLock({ device }), !samples.isEmpty else { return }
		samples.withUnsafeBufferPointer {
			device.pushInterleavedInt16($0.baseAddress!, frameCount: UInt(samples.count / 2), channels: 2)
		}
	}
}
