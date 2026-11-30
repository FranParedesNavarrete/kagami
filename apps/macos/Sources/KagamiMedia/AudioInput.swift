@preconcurrency import AVFoundation
import AudioToolbox
import CoreAudio
import Foundation
import KagamiCore

public struct AudioInputDevice: Identifiable, Equatable, Hashable, Sendable {
	public var id: String { uid }
	public let uid: String
	public let name: String
}

public enum AudioInputError: Error, LocalizedError {
	case deviceNotFound(String)
	case microphoneDenied
	case engineFailed(String)

	public var errorDescription: String? {
		switch self {
		case .deviceNotFound(let name): "Audio input \(name) is not connected."
		case .microphoneDenied: "Microphone access is denied."
		case .engineFailed(let reason): reason
		}
	}
}

/// Dispositivos de entrada de CoreAudio (BlackHole, interfaces, microfonos).
public enum AudioInputDevices {
	public static func list() -> [AudioInputDevice] {
		var address = AudioObjectPropertyAddress(
			mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal,
			mElement: kAudioObjectPropertyElementMain)
		var size: UInt32 = 0
		guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr
		else { return [] }
		var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
		guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids) == noErr
		else { return [] }
		return ids.compactMap { id in
			guard inputChannelCount(id) > 0, let uid = stringProperty(id, kAudioDevicePropertyDeviceUID),
				let name = stringProperty(id, kAudioObjectPropertyName)
			else { return nil }
			return AudioInputDevice(uid: uid, name: name)
		}
		.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
	}

	static func deviceID(forUID uid: String) -> AudioObjectID? {
		var address = AudioObjectPropertyAddress(
			mSelector: kAudioHardwarePropertyTranslateUIDToDevice, mScope: kAudioObjectPropertyScopeGlobal,
			mElement: kAudioObjectPropertyElementMain)
		var cfUID = uid as CFString
		var deviceID = AudioObjectID(kAudioObjectUnknown)
		var size = UInt32(MemoryLayout<AudioObjectID>.size)
		let status = withUnsafeMutablePointer(to: &cfUID) { uidPointer in
			AudioObjectGetPropertyData(
				AudioObjectID(kAudioObjectSystemObject), &address, UInt32(MemoryLayout<CFString>.size), uidPointer,
				&size, &deviceID)
		}
		return status == noErr && deviceID != kAudioObjectUnknown ? deviceID : nil
	}

	private static func inputChannelCount(_ id: AudioObjectID) -> Int {
		var address = AudioObjectPropertyAddress(
			mSelector: kAudioDevicePropertyStreamConfiguration, mScope: kAudioDevicePropertyScopeInput,
			mElement: kAudioObjectPropertyElementMain)
		var size: UInt32 = 0
		guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr, size > 0 else { return 0 }
		let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
		defer { raw.deallocate() }
		guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, raw) == noErr else { return 0 }
		let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
		return list.reduce(0) { $0 + Int($1.mNumberChannels) }
	}

	private static func stringProperty(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
		var address = AudioObjectPropertyAddress(
			mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
		var value: Unmanaged<CFString>?
		var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
		guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr, let value else { return nil }
		return value.takeRetainedValue() as String
	}
}

/// Avisa cuando aparece o desaparece un dispositivo de audio (p. ej. se
/// instala o se conecta BlackHole) para refrescar la lista del menu.
public final class AudioDeviceWatcher: @unchecked Sendable {
	private var address = AudioObjectPropertyAddress(
		mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal,
		mElement: kAudioObjectPropertyElementMain)
	private let block: AudioObjectPropertyListenerBlock

	public init(onChange: @escaping @Sendable () -> Void) {
		block = { _, _ in onChange() }
		AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main, block)
	}

	deinit {
		AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main, block)
	}
}

/// Captura un dispositivo de entrada con un AudioUnit HAL (AUHAL, solo
/// entrada) y lo mete en el mismo pipeline que el audio de ScreenCaptureKit
/// (conversion a Int16 estereo 48 kHz y buffer de jitter). Sirve para
/// BlackHole, como la fuente "Input device" del web. AVAudioEngine no se usa:
/// con un dispositivo de entrada distinto del de salida no entregaba tramas.
public final class AudioInputCapture: @unchecked Sendable {
	private let sink: MediaSink
	private var unit: AudioUnit?
	private var converter: PCMConverter?
	private var layout: PCMLayout?
	private var scratch: UnsafeMutableRawPointer?
	private var scratchBytes = 0
	private var received: UInt64 = 0
	private let lock = NSLock()

	public init(sink: MediaSink) { self.sink = sink }

	deinit { stop() }

	public var isRunning: Bool { lock.withLock { unit != nil } }

	/// Tramas recibidas del dispositivo desde que arranco (diagnostico).
	public var receivedFrames: UInt64 { lock.withLock { received } }

	/// Frecuencia nativa del dispositivo capturado (0 si no hay captura).
	public var inputSampleRate: Double { lock.withLock { layout?.sampleRate ?? 0 } }

	/// Estado del permiso de microfono (hace falta tambien para dispositivos
	/// virtuales como BlackHole).
	public static func requestAccess() async -> Bool {
		switch AVCaptureDevice.authorizationStatus(for: .audio) {
		case .authorized: return true
		case .notDetermined: return await AVCaptureDevice.requestAccess(for: .audio)
		default: return false
		}
	}

	public func start(deviceUID: String, deviceName: String) async throws {
		stop()
		guard await Self.requestAccess() else { throw AudioInputError.microphoneDenied }
		guard let deviceID = AudioInputDevices.deviceID(forUID: deviceUID) else {
			throw AudioInputError.deviceNotFound(deviceName)
		}
		var description = AudioComponentDescription(
			componentType: kAudioUnitType_Output, componentSubType: kAudioUnitSubType_HALOutput,
			componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
		guard let component = AudioComponentFindNext(nil, &description) else {
			throw AudioInputError.engineFailed("HAL audio unit unavailable")
		}
		var created: AudioUnit?
		guard AudioComponentInstanceNew(component, &created) == noErr, let unit = created else {
			throw AudioInputError.engineFailed("Could not create the audio unit")
		}
		func check(_ status: OSStatus, _ what: String) throws {
			guard status == noErr else {
				AudioComponentInstanceDispose(unit)
				throw AudioInputError.engineFailed("\(what) failed (\(status))")
			}
		}
		var on: UInt32 = 1
		var off: UInt32 = 0
		try check(
			AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &on, 4),
			"Enabling input")
		try check(
			AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &off, 4),
			"Disabling output")
		var device = deviceID
		try check(
			AudioUnitSetProperty(
				unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &device,
				UInt32(MemoryLayout<AudioDeviceID>.size)), "Selecting the device")

		var hardware = AudioStreamBasicDescription()
		var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
		try check(
			AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 1, &hardware, &size),
			"Reading the device format")
		guard hardware.mSampleRate > 0, hardware.mChannelsPerFrame > 0 else {
			AudioComponentInstanceDispose(unit)
			throw AudioInputError.deviceNotFound(deviceName)
		}
		// Float32 intercalado a la frecuencia del dispositivo; el conversor
		// pasa a 48 kHz estereo.
		let channels = hardware.mChannelsPerFrame
		var format = AudioStreamBasicDescription(
			mSampleRate: hardware.mSampleRate, mFormatID: kAudioFormatLinearPCM,
			mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, mBytesPerPacket: 4 * channels,
			mFramesPerPacket: 1, mBytesPerFrame: 4 * channels, mChannelsPerFrame: channels, mBitsPerChannel: 32,
			mReserved: 0)
		try check(
			AudioUnitSetProperty(
				unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, &format,
				UInt32(MemoryLayout<AudioStreamBasicDescription>.size)), "Setting the capture format")

		var callback = AURenderCallbackStruct(
			inputProc: { refCon, flags, timestamp, bus, frames, _ in
				Unmanaged<AudioInputCapture>.fromOpaque(refCon).takeUnretainedValue()
					.render(flags: flags, timestamp: timestamp, bus: bus, frames: frames)
			}, inputProcRefCon: Unmanaged.passUnretained(self).toOpaque())
		try check(
			AudioUnitSetProperty(
				unit, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0, &callback,
				UInt32(MemoryLayout<AURenderCallbackStruct>.size)), "Setting the input callback")
		try check(AudioUnitInitialize(unit), "Initializing the audio unit")

		lock.withLock {
			self.unit = unit
			layout = PCMLayout(format)
			converter = nil
			received = 0
			scratchBytes = 8192 * Int(format.mBytesPerFrame)
			scratch = UnsafeMutableRawPointer.allocate(byteCount: scratchBytes, alignment: 16)
		}
		let status = AudioOutputUnitStart(unit)
		if status != noErr {
			stop()
			throw AudioInputError.engineFailed("Starting the audio unit failed (\(status))")
		}
	}

	public func stop() {
		let (running, buffer) = lock.withLock { () -> (AudioUnit?, UnsafeMutableRawPointer?) in
			defer {
				unit = nil
				scratch = nil
			}
			return (unit, scratch)
		}
		if let running {
			AudioOutputUnitStop(running)
			AudioUnitUninitialize(running)
			AudioComponentInstanceDispose(running)
		}
		buffer?.deallocate()
	}

	// Hilo de audio del dispositivo: el unit esta vivo mientras dure el callback.
	private func render(
		flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>, timestamp: UnsafePointer<AudioTimeStamp>,
		bus: UInt32, frames: UInt32
	) -> OSStatus {
		guard let (unit, layout, scratch, capacity) = lock.withLock({ () -> (AudioUnit, PCMLayout, UnsafeMutableRawPointer, Int)? in
			guard let unit, let layout, let scratch else { return nil }
			return (unit, layout, scratch, scratchBytes)
		}) else { return noErr }
		let bytes = Int(frames) * layout.channels * 4
		guard bytes <= capacity else { return noErr }
		var list = AudioBufferList(
			mNumberBuffers: 1,
			mBuffers: AudioBuffer(mNumberChannels: UInt32(layout.channels), mDataByteSize: UInt32(bytes), mData: scratch))
		let status = AudioUnitRender(unit, flags, timestamp, bus, frames, &list)
		guard status == noErr else { return status }
		let pcm: [Int16] = lock.withLock {
			received += UInt64(frames)
			if converter?.layout != layout { converter = PCMConverter(layout: layout) }
			return converter?.convert(planes: [UnsafeRawBufferPointer(start: scratch, count: bytes)], frames: Int(frames)) ?? []
		}
		sink.pushAudio(pcm)
		return noErr
	}
}
