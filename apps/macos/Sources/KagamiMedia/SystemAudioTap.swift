import AudioToolbox
import CoreAudio
import Foundation
import KagamiCore

public enum SystemAudioTapError: Error, LocalizedError {
	case unsupported
	case permissionDenied
	case failed(String, OSStatus)

	public var errorDescription: String? {
		switch self {
		case .unsupported: "Muting needs macOS 14.2 or later."
		case .permissionDenied: "System audio recording access is denied."
		case .failed(let what, let status): "\(what) failed (\(status))."
		}
	}
}

/// Captura el audio de todo el sistema con un process tap de Core Audio y lo
/// silencia en las salidas locales (`mutedWhenTapped`): la tele lo oye y este
/// Mac no. ScreenCaptureKit no sirve para esto porque captura DESPUES del
/// mezclador y no puede silenciar la salida.
///
/// Mientras esta en marcha el Mac esta mudo, asi que `stop()` es idempotente y
/// se llama en cada salida (parar, desconectar, pausar, cerrar la app). Un tap
/// privado ademas lo destruye el HAL si el proceso muere, de modo que un
/// cuelgue no deja el Mac sin sonido.
public final class SystemAudioTap: @unchecked Sendable {
	public static var isSupported: Bool {
		ProcessInfo.processInfo.isOperatingSystemAtLeast(OperatingSystemVersion(majorVersion: 14, minorVersion: 2, patchVersion: 0))
	}

	/// Sin API publica para consultar el permiso de captura de audio: con el
	/// permiso denegado el tap se crea igual pero entrega silencio. Se pregunta a
	/// TCC (cargado en caliente; si el simbolo faltara, se asume que no esta
	/// denegado y es el sistema quien pide el permiso al arrancar el tap).
	static var isPermissionDenied: Bool {
		typealias Preflight = @convention(c) (CFString, CFDictionary?) -> Int
		guard let handle = dlopen("/System/Library/PrivateFrameworks/TCC.framework/Versions/A/TCC", RTLD_NOW),
			let symbol = dlsym(handle, "TCCAccessPreflight")
		else { return false }
		return unsafeBitCast(symbol, to: Preflight.self)("kTCCServiceAudioCapture" as CFString, nil) == 1
	}

	private let sink: MediaSink
	private let lock = NSLock()
	private var tapID = AudioObjectID(kAudioObjectUnknown)
	private var aggregateID = AudioObjectID(kAudioObjectUnknown)
	private var procID: AudioDeviceIOProcID?
	private var converter: PCMConverter?
	private var isRunning = false
	private var level = AudioLevel()

	public init(sink: MediaSink) { self.sink = sink }

	deinit { stop() }

	public var running: Bool { lock.withLock { isRunning } }

	/// Pico y energia de lo entregado al sink desde que arranco (diagnostico).
	public var deliveredLevel: AudioLevel { lock.withLock { level } }

	public func start() throws {
		guard Self.isSupported else { throw SystemAudioTapError.unsupported }
		stop()
		guard !Self.isPermissionDenied else { throw SystemAudioTapError.permissionDenied }
		if #available(macOS 14.2, *) { try startTap() }
	}

	/// Idempotente. El orden importa: primero se para el IOProc (ya no se
	/// entrega audio) y por ultimo se destruye el tap, que es lo que devuelve el
	/// sonido al altavoz.
	public func stop() {
		let (proc, aggregate, tap) = lock.withLock { () -> (AudioDeviceIOProcID?, AudioObjectID, AudioObjectID) in
			defer {
				procID = nil
				aggregateID = AudioObjectID(kAudioObjectUnknown)
				tapID = AudioObjectID(kAudioObjectUnknown)
				isRunning = false
				converter = nil
			}
			return (procID, aggregateID, tapID)
		}
		if aggregate != kAudioObjectUnknown {
			if let proc {
				AudioDeviceStop(aggregate, proc)
				AudioDeviceDestroyIOProcID(aggregate, proc)
			}
			AudioHardwareDestroyAggregateDevice(aggregate)
		}
		if tap != kAudioObjectUnknown, #available(macOS 14.2, *) { AudioHardwareDestroyProcessTap(tap) }
	}

	@available(macOS 14.2, *)
	private func startTap() throws {
		// El proceso propio solo tiene objeto de audio si ya uso el HAL; sin el,
		// no hay nada suyo que excluir (el audio de libwebrtc no sale por el HAL).
		let excluded = Self.ownProcessObject().map { [$0] } ?? []
		let description = CATapDescription(stereoGlobalTapButExcludeProcesses: excluded)
		description.name = "kagami"
		description.uuid = UUID()
		description.isPrivate = true
		description.muteBehavior = .mutedWhenTapped

		var tap = AudioObjectID(kAudioObjectUnknown)
		var status = AudioHardwareCreateProcessTap(description, &tap)
		guard status == noErr else { throw SystemAudioTapError.failed("Creating the audio tap", status) }

		let aggregateUID = UUID().uuidString
		let properties: [String: Any] = [
			kAudioAggregateDeviceNameKey: "kagami audio tap",
			kAudioAggregateDeviceUIDKey: aggregateUID,
			kAudioAggregateDeviceIsPrivateKey: true,
			kAudioAggregateDeviceTapAutoStartKey: true,
			kAudioAggregateDeviceTapListKey: [
				[
					kAudioSubTapUIDKey: description.uuid.uuidString,
					kAudioSubTapDriftCompensationKey: true,
				]
			],
		]
		var aggregate = AudioObjectID(kAudioObjectUnknown)
		status = AudioHardwareCreateAggregateDevice(properties as CFDictionary, &aggregate)
		guard status == noErr else {
			AudioHardwareDestroyProcessTap(tap)
			throw SystemAudioTapError.failed("Creating the aggregate device", status)
		}

		// Todo lo creado hasta aqui se deshace si un paso posterior falla: un
		// tap huerfano dejaria el Mac mudo.
		func unwind(_ what: String, _ status: OSStatus) -> SystemAudioTapError {
			AudioHardwareDestroyAggregateDevice(aggregate)
			AudioHardwareDestroyProcessTap(tap)
			return .failed(what, status)
		}

		var format = AudioStreamBasicDescription()
		var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
		var address = AudioObjectPropertyAddress(
			mSelector: kAudioTapPropertyFormat, mScope: kAudioObjectPropertyScopeGlobal,
			mElement: kAudioObjectPropertyElementMain)
		status = AudioObjectGetPropertyData(tap, &address, 0, nil, &size, &format)
		guard status == noErr, format.mSampleRate > 0, format.mChannelsPerFrame > 0 else {
			throw unwind("Reading the tap format", status)
		}

		lock.withLock {
			converter = PCMConverter(layout: PCMLayout(format))
			level = AudioLevel()
		}
		var proc: AudioDeviceIOProcID?
		status = AudioDeviceCreateIOProcIDWithBlock(&proc, aggregate, nil) { [weak self] _, input, _, _, _ in
			self?.render(input)
		}
		guard status == noErr, let proc else { throw unwind("Creating the IO proc", status) }
		status = AudioDeviceStart(aggregate, proc)
		guard status == noErr else {
			AudioDeviceDestroyIOProcID(aggregate, proc)
			throw unwind("Starting the aggregate device", status)
		}
		lock.withLock {
			tapID = tap
			aggregateID = aggregate
			procID = proc
			isRunning = true
		}
	}

	private static func ownProcessObject() -> AudioObjectID? {
		var pid = getpid()
		var address = AudioObjectPropertyAddress(
			mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject, mScope: kAudioObjectPropertyScopeGlobal,
			mElement: kAudioObjectPropertyElementMain)
		var object = AudioObjectID(kAudioObjectUnknown)
		var size = UInt32(MemoryLayout<AudioObjectID>.size)
		let status = AudioObjectGetPropertyData(
			AudioObjectID(kAudioObjectSystemObject), &address, UInt32(MemoryLayout<pid_t>.size), &pid, &size, &object)
		return status == noErr && object != kAudioObjectUnknown ? object : nil
	}

	// Hilo de audio del aggregate device.
	private func render(_ input: UnsafePointer<AudioBufferList>) {
		let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
		let pcm: [Int16] = lock.withLock {
			guard var converter else { return [] }
			let out = converter.convert(list)
			self.converter = converter
			level.add(out)
			return out
		}
		sink.pushAudio(pcm)
	}
}

/// Nivel acumulado de lo entregado (para verificar que el tap no entrega silencio).
public struct AudioLevel: Sendable {
	public private(set) var frames: UInt64 = 0
	public private(set) var peak: Int16 = 0
	private var sumSquares = 0.0

	public init() {}

	mutating func add(_ samples: [Int16]) {
		frames += UInt64(samples.count / 2)
		for sample in samples {
			peak = max(peak, sample == .min ? .max : abs(sample))
			sumSquares += Double(sample) * Double(sample)
		}
	}

	/// RMS en dBFS (-infinito se devuelve como -120).
	public var rmsDbfs: Double {
		guard frames > 0, sumSquares > 0 else { return -120 }
		return 20 * log10(sqrt(sumSquares / Double(frames * 2)) / 32768)
	}
}
