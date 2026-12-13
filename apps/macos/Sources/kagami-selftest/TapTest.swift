import AudioToolbox
import CoreAudio
import Foundation
import KagamiAudioBridge
import KagamiCore
import KagamiMedia
@preconcurrency import WebRTC

// --tap-test: reproduce un tono con afplay y comprueba que el process tap
// silenciador lo entrega al sink con nivel, y que al parar no queda ningun tap
// ni aggregate device vivo (un tap huerfano dejaria el Mac mudo).

/// Escribe un WAV PCM16 estereo con un seno de 440 Hz.
func writeToneWAV(path: String, seconds: Double, amplitude: Double, rate: Int = 44_100) throws {
	let frames = Int(seconds * Double(rate))
	var data = Data()
	func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
	func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
	data.append("RIFF".data(using: .ascii)!)
	u32(UInt32(36 + frames * 4))
	data.append("WAVEfmt ".data(using: .ascii)!)
	u32(16); u16(1); u16(2); u32(UInt32(rate)); u32(UInt32(rate * 4)); u16(4); u16(16)
	data.append("data".data(using: .ascii)!)
	u32(UInt32(frames * 4))
	for i in 0..<frames {
		let v = Int16(sin(2 * .pi * 440 * Double(i) / Double(rate)) * amplitude * 32767)
		u16(UInt16(bitPattern: v)); u16(UInt16(bitPattern: v))
	}
	try data.write(to: URL(fileURLWithPath: path))
}

/// Ids de los objetos de un selector global de la lista del HAL.
func hardwareObjects(_ selector: AudioObjectPropertySelector) -> [AudioObjectID] {
	var address = AudioObjectPropertyAddress(
		mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
	var size: UInt32 = 0
	guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr
	else { return [] }
	var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
	guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids) == noErr
	else { return [] }
	return ids
}

func deviceNames() -> [String] {
	hardwareObjects(kAudioHardwarePropertyDevices).map { id in
		var address = AudioObjectPropertyAddress(
			mSelector: kAudioObjectPropertyName, mScope: kAudioObjectPropertyScopeGlobal,
			mElement: kAudioObjectPropertyElementMain)
		var value: Unmanaged<CFString>?
		var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
		_ = AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value)
		return "\(id):\(value?.takeRetainedValue() as String? ?? "?")"
	}
}

/// Energia de la senal en 440 Hz (Goertzel) frente a la total, canal izquierdo.
func toneShare(_ data: Data) -> (rmsDbfs: Double, toneDbfs: Double) {
	let count = data.count / 4
	guard count > 4800 else { return (-120, -120) }
	let left: [Double] = data.withUnsafeBytes { raw in
		let samples = raw.bindMemory(to: Int16.self)
		return (0..<count).map { Double(samples[$0 * 2]) / 32768 }
	}
	let omega = 2 * Double.pi * 440 / 48000
	let coefficient = 2 * cos(omega)
	var s1 = 0.0, s2 = 0.0, sumSquares = 0.0
	for x in left {
		let s0 = x + coefficient * s1 - s2
		s2 = s1
		s1 = s0
		sumSquares += x * x
	}
	let power = s1 * s1 + s2 * s2 - coefficient * s1 * s2
	let amplitude = 2 * power.squareRoot() / Double(count)
	return (10 * log10(max(sumSquares / Double(count), 1e-12)), 20 * log10(max(amplitude / 2.0.squareRoot(), 1e-9)))
}

/// Tap -> sink -> Opus -> receptor libwebrtc en el mismo proceso.
@MainActor
func runTapEndToEnd(wav: String, seconds: Double) async -> (tap: AudioLevel, share: (rmsDbfs: Double, toneDbfs: Double))? {
	let engine = MediaEngine(settings: QualitySettings(), canvasWidth: 1280, canvasHeight: 720)
	let recorder = KGMRecordingAudioDevice()
	let factory = KGMMakePeerConnectionFactory(RTCDefaultVideoEncoderFactory(), RTCDefaultVideoDecoderFactory(), recorder)
	let observer = ReceiverObserver()
	let config = RTCConfiguration()
	config.iceServers = []
	config.sdpSemantics = .unifiedPlan
	let receiver = factory.peerConnection(
		with: config, constraints: RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil),
		delegate: observer)!
	nonisolated(unsafe) var sender: MirrorPeer?
	observer.onCandidate = { c in
		let candidate = ICECandidate(candidate: c.sdp, sdpMid: c.sdpMid, sdpMLineIndex: Int(c.sdpMLineIndex))
		Task { @MainActor in sender?.addRemoteCandidate(candidate) }
	}
	let candidates = CandidateBox()
	guard let peer = try? engine.makePeer(onCandidate: { c in Task { await candidates.add(c) } }, onConnectionChange: { _ in })
	else { return nil }
	sender = peer
	do {
		let offer = try await peer.createOffer()
		try await receiver.setRemoteDescription(RTCSessionDescription(type: .offer, sdp: offer.sdp))
		let answer = try await receiver.answer(for: RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil))
		try await receiver.setLocalDescription(answer)
		try await peer.setRemoteAnswer(SessionDescription(type: .answer, sdp: answer.sdp))
		for c in await candidates.drain() {
			Task { try? await receiver.add(RTCIceCandidate(sdp: c.candidate, sdpMLineIndex: Int32(c.sdpMLineIndex ?? 0), sdpMid: c.sdpMid)) }
		}
	} catch {
		print("FAIL: negotiation: \(error)")
		return nil
	}
	let sink = MediaSink()
	sink.bind(engine)
	let tap = SystemAudioTap(sink: sink)
	do { try tap.start() } catch {
		print("FAIL: start: \(error)")
		return nil
	}
	print("tap running=\(tap.running); taps now=\(hardwareObjects(kAudioHardwarePropertyTapList).count)")
	let player = Process()
	player.executableURL = URL(fileURLWithPath: "/usr/bin/afplay")
	player.arguments = [wav]
	try? player.run()
	try? await Task.sleep(for: .seconds(seconds))
	let level = tap.deliveredLevel
	let delivered = engine.audioDevice.deliveredFrames
	player.terminate()
	tap.stop()
	tap.stop()
	try? await Task.sleep(for: .milliseconds(500))
	let recorded = recorder.recordedSamples
	print("tap: frames=\(level.frames) peak=\(level.peak) rms=\(String(format: "%.1f", level.rmsDbfs)) dBFS; libwebrtc pulled \(delivered) frames; receiver recorded \(recorded.count / 4) frames")
	peer.close()
	receiver.close()
	return (level, toneShare(recorded.suffix(from: min(recorded.count, 48000 * 4)).withUnsafeBytes { Data($0) }))
}

@MainActor
func runTapTest(arguments: [String]) async -> Bool {
	let seconds = arguments.firstIndex(of: "--seconds").flatMap { Double(arguments[$0 + 1]) } ?? 6
	print("macOS tap supported: \(SystemAudioTap.isSupported)")
	let tapsBefore = hardwareObjects(kAudioHardwarePropertyTapList).count
	let devicesBefore = deviceNames()
	print("before: taps=\(tapsBefore) devices=\(devicesBefore.count)")

	let wav = NSTemporaryDirectory() + "kagami-tap-tone.wav"
	do { try writeToneWAV(path: wav, seconds: seconds + 2, amplitude: 0.3) } catch {
		print("FAIL: tone: \(error)")
		return false
	}
	// Referencia: sin el tono, el nivel que ya hay en el sistema (otra app sonando).
	let baselineSink = MediaSink()
	let probe = SystemAudioTap(sink: baselineSink)
	try? probe.start()
	try? await Task.sleep(for: .seconds(1.5))
	let baseline = probe.deliveredLevel
	probe.stop()
	print(String(format: "baseline without tone: peak=%d rms=%.1f dBFS", baseline.peak, baseline.rmsDbfs))
	try? await Task.sleep(for: .milliseconds(300))

	guard let result = await runTapEndToEnd(wav: wav, seconds: seconds) else { return false }
	let tapsAfter = hardwareObjects(kAudioHardwarePropertyTapList).count
	let devicesAfter = deviceNames()
	print(String(format: "receiver (decoded): rms=%.1f dBFS, 440 Hz component=%.1f dBFS (Goertzel, approximate; the tone is sent at -13.4 dBFS rms)", result.share.rmsDbfs, result.share.toneDbfs))
	print("after stop: taps=\(tapsAfter) devices=\(devicesAfter.count) leftover=\(Set(devicesAfter).subtracting(devicesBefore))")
	try? FileManager.default.removeItem(atPath: wav)

	let ok = SystemAudioTap.isSupported && result.tap.rmsDbfs > -30 && result.tap.rmsDbfs > baseline.rmsDbfs + 6
		&& result.share.toneDbfs > -30 && tapsAfter == tapsBefore && Set(devicesAfter) == Set(devicesBefore)
	print(ok ? "TAP PASS" : "TAP FAIL")
	return ok
}
