import Foundation
import KagamiAudioBridge
import KagamiCore
import KagamiMedia
@preconcurrency import WebRTC

// Prueba medible del audio de sistema: un seno continuo entra por el
// dispositivo (con la llegada a rafagas y con jitter de ScreenCaptureKit),
// viaja por Opus y libwebrtc hasta un receptor en el mismo proceso, y se
// analiza el PCM decodificado: discontinuidades, silencios insertados y
// estabilidad del nivel.

struct SineProfile {
	var name: String
	/// Tamaño de cada entrega a `pushInterleavedInt16`.
	var chunkFrames: Int
	/// Retraso aleatorio maximo (ms) sobre el instante ideal de cada entrega.
	var jitterMs: Double
	/// Desviacion del reloj de la fuente respecto al de salida (ppm).
	var driftPpm: Double
	/// Cada N entregas, una pausa larga (ms) seguida de la entrega atrasada de golpe.
	var stallEvery: Int = 0
	var stallMs: Double = 0
	/// Cada N entregas, M entregas seguidas de ceros digitales (pausa real de la fuente).
	var zeroEvery: Int = 0
	var zeroChunks: Int = 0
	/// Calendario de llegadas grabado de ScreenCaptureKit real: (ms, tramas).
	var trace: [(ms: Double, frames: Int)]?

	static let steady = SineProfile(name: "steady-10ms", chunkFrames: 480, jitterMs: 0, driftPpm: 0)
	static let sck = SineProfile(name: "sck-1024f-jitter8ms", chunkFrames: 1024, jitterMs: 8, driftPpm: 0)
	static let sckDrift = SineProfile(name: "sck-1024f-jitter8ms-drift+300ppm", chunkFrames: 1024, jitterMs: 8, driftPpm: 300)
	static let sckSlow = SineProfile(name: "sck-slow-source-0.19%", chunkFrames: 960, jitterMs: 4, driftPpm: 1900)
	static let sckFast = SineProfile(name: "sck-fast-source+0.19%", chunkFrames: 960, jitterMs: 4, driftPpm: -1900)
	static let sckStall = SineProfile(
		name: "sck-1024f-jitter8ms-stall60ms-per-2s", chunkFrames: 1024, jitterMs: 8, driftPpm: 0, stallEvery: 94, stallMs: 60)
	static let pauses = SineProfile(
		name: "pauses-0.1s-every-3s", chunkFrames: 480, jitterMs: 0, driftPpm: 0, zeroEvery: 300, zeroChunks: 10)
	static func pause(_ chunks: Int) -> SineProfile {
		SineProfile(name: "pause-\(chunks * 10)ms", chunkFrames: 480, jitterMs: 0, driftPpm: 0, zeroEvery: Int(ProcessInfo.processInfo.environment["PAUSE_EVERY"] ?? "300") ?? 300, zeroChunks: chunks)
	}
	static func replay(path: String) -> SineProfile? {
		guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
		let entries = text.split(separator: "\n").compactMap { line -> (Double, Int)? in
			let parts = line.split(separator: " ")
			guard parts.count == 2, let ms = Double(parts[0]), let frames = Int(parts[1]) else { return nil }
			return (ms, frames)
		}
		guard entries.count > 10 else { return nil }
		return SineProfile(name: "sck-real-trace-replay", chunkFrames: entries[0].1, jitterMs: 0, driftPpm: 0, trace: entries)
	}
	static let all: [SineProfile] = [.steady, .sck, .sckDrift, .sckStall, .pauses]
}

let sineFrequency = Double(ProcessInfo.processInfo.environment["SINE_HZ"] ?? "440") ?? 440.0
let sineAmplitude = 8000.0

/// Productor en su propio hilo: seno continuo, entregas a rafagas con jitter.
final class SineProducer: @unchecked Sendable {
	private let profile: SineProfile
	private let push: @Sendable ([Int16], Int) -> Void
	private var thread: Thread?
	private let stopFlag = NSLock()
	private var stopped = false
	private(set) var maxGapMs = 0.0

	init(profile: SineProfile, push: @escaping @Sendable ([Int16], Int) -> Void) {
		self.profile = profile
		self.push = push
	}

	func start() {
		let thread = Thread { [self] in run() }
		thread.qualityOfService = .userInteractive
		self.thread = thread
		thread.start()
	}

	func stop() { stopFlag.withLock { stopped = true } }

	private func run() {
		var generator = SystemRandomNumberGenerator()
		let start = DispatchTime.now().uptimeNanoseconds
		let chunkSeconds = Double(profile.chunkFrames) / 48000 * (1 + profile.driftPpm / 1e6)
		var phase = 0.0
		var k = 0
		var traceLoop = 0.0
		var lastArrival = 0.0
		var lastDelivered = 0.0
		while !stopFlag.withLock({ stopped }) {
			k += 1
			var traceFrames = profile.chunkFrames
			var due = Double(k) * chunkSeconds
			if let trace = profile.trace {
				let index = (k - 1) % trace.count
				if index == 0, k > 1 { traceLoop += (trace[trace.count - 1].ms + 21.3) / 1000 }
				due = traceLoop + trace[index].ms / 1000
				traceFrames = trace[index].frames
			}
			if profile.stallEvery > 0, k % profile.stallEvery == 0 { due += profile.stallMs / 1000 }
			due += Double.random(in: 0...profile.jitterMs, using: &generator) / 1000
			due = max(due, lastArrival)
			lastArrival = due
			let target = start + UInt64(due * 1e9)
			while true {
				let now = DispatchTime.now().uptimeNanoseconds
				if now >= target { break }
				let remaining = Double(target - now) / 1e9
				if remaining > 0.002 { Thread.sleep(forTimeInterval: remaining - 0.001) }
			}
			var samples = [Int16](repeating: 0, count: traceFrames * 2)
			for i in 0..<traceFrames {
				let inPause = profile.zeroEvery > 0 && (k % profile.zeroEvery) < profile.zeroChunks
				let mode = ProcessInfo.processInfo.environment["PAUSE_MODE"] ?? "zero"
				let value: Int16
				if !inPause { value = Int16(sin(phase) * sineAmplitude) }
				else if mode == "dip" { value = Int16(sin(phase) * sineAmplitude * 0.1) }
				else if mode == "phase" { value = Int16(sin(phase + 2.0) * sineAmplitude) }
				else { value = 0 }
				phase += 2 * .pi * sineFrequency / 48000
				samples[i * 2] = value
				samples[i * 2 + 1] = value
			}
			let delivered = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9
			maxGapMs = max(maxGapMs, (delivered - lastDelivered) * 1000)
			lastDelivered = delivered
			push(samples, traceFrames)
		}
	}
}

struct AudioAnalysis {
	var seconds: Double
	var medianDbfs: Double
	var levelSpreadDb: Double
	var dropoutWindows: Int
	var silentPercent: Double
	var discontinuities: Int
	var hardDiscontinuities: Int

	var summary: String {
		String(
			format: "analyzed %.1fs | level median %.1f dBFS (sent -15.3), p5..p95 spread %.1f dB | silence runs(>=10ms)=%d (%.1f%% of time) | discontinuities: %d (hard: %d)",
			seconds, medianDbfs, levelSpreadDb, dropoutWindows, silentPercent, discontinuities, hardDiscontinuities)
	}
}

/// Analiza el canal izquierdo de un seno de `sineFrequency` Hz decodificado.
func analyzeSine(_ data: Data, skipSeconds: Double = 1.5, tailSeconds: Double = 0.3) -> AudioAnalysis? {
	let count = data.count / MemoryLayout<Int16>.size / 2
	let left: [Double] = data.withUnsafeBytes { raw in
		let samples = raw.bindMemory(to: Int16.self)
		return (0..<count).map { Double(samples[$0 * 2]) }
	}
	guard let first = left.firstIndex(where: { abs($0) > 500 }),
		let last = left.lastIndex(where: { abs($0) > 500 })
	else { return nil }
	let from = first + Int(skipSeconds * 48000)
	let to = last - Int(tailSeconds * 48000)
	guard to - from > 48000 else { return nil }
	let x = Array(left[from..<to])

	let window = 960
	var rms: [Double] = []
	var index = 0
	while index + window <= x.count {
		let slice = x[index..<index + window]
		rms.append((slice.reduce(0) { $0 + $1 * $1 } / Double(window)).squareRoot())
		index += window
	}
	let sorted = rms.sorted()
	let median = sorted[sorted.count / 2]
	func dbfs(_ v: Double) -> Double { 20 * log10(max(v, 1e-9) / 32768) }
	let p5 = sorted[sorted.count * 5 / 100], p95 = sorted[sorted.count * 95 / 100]

	// Ventanas de 10 ms con menos del 30 % del nivel mediano: silencio insertado.
	var dropouts = 0
	var silentWindows = 0
	var totalWindows = 0
	var inDrop = false
	let half = 480
	var h = 0
	while h + half <= x.count {
		let slice = x[h..<h + half]
		let level = (slice.reduce(0) { $0 + $1 * $1 } / Double(half)).squareRoot()
		totalWindows += 1
		if level < median * 0.3 {
			silentWindows += 1
			if !inDrop { dropouts += 1 }
			inDrop = true
		} else {
			inDrop = false
		}
		h += half
	}

	// Un seno puro cumple x[n] = 2cos(w)x[n-1] - x[n-2]; un salto de fase o un
	// corte rompe la recurrencia y deja un pico de residuo.
	let c = 2 * cos(2 * .pi * sineFrequency / 48000)
	let amplitude = median * 2.0.squareRoot()
	let threshold = 0.15 * amplitude
	var discontinuities = 0
	var hard = 0
	var lastSpike = -10_000
	for n in 2..<x.count {
		let residual = x[n] - c * x[n - 1] + x[n - 2]
		if abs(residual) > threshold {
			if n - lastSpike > 96 {
				discontinuities += 1
				if abs(residual) > 0.6 * amplitude { hard += 1 }
			}
			lastSpike = n
		}
	}
	return AudioAnalysis(
		seconds: Double(x.count) / 48000, medianDbfs: dbfs(median), levelSpreadDb: dbfs(p95) - dbfs(p5),
		dropoutWindows: dropouts, silentPercent: 100 * Double(silentWindows) / Double(max(1, totalWindows)),
		discontinuities: discontinuities, hardDiscontinuities: hard)
}

@MainActor
func runAudioTest(profile: SineProfile, seconds: Double, processing: Bool, legacy: (buffering: Bool, frameCount: Bool)) async -> AudioAnalysis? {
	var settings = QualitySettings()
	settings.mode = .movie
	let engine = MediaEngine(settings: settings, canvasWidth: 1280, canvasHeight: 720, audioProcessing: processing)

	let recorder = KGMRecordingAudioDevice()
	let receiverFactory = KGMMakePeerConnectionFactory(
		RTCDefaultVideoEncoderFactory(), RTCDefaultVideoDecoderFactory(), recorder)
	let observer = ReceiverObserver()
	let config = RTCConfiguration()
	config.iceServers = []
	config.sdpSemantics = .unifiedPlan
	let receiver = receiverFactory.peerConnection(
		with: config, constraints: RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil),
		delegate: observer)!
	nonisolated(unsafe) var sender: MirrorPeer?
	observer.onCandidate = { c in
		let candidate = ICECandidate(candidate: c.sdp, sdpMid: c.sdpMid, sdpMLineIndex: Int(c.sdpMLineIndex))
		Task { @MainActor in sender?.addRemoteCandidate(candidate) }
	}
	let candidates = CandidateBox()
	let peer = try! engine.makePeer(
		onCandidate: { c in Task { await candidates.add(c) } }, onConnectionChange: { _ in })
	sender = peer
	do {
		let offer = try await peer.createOffer()
		if ProcessInfo.processInfo.environment["DUMP_SDP"] != nil {
			for line in offer.sdp.components(separatedBy: "\r\n") where line.contains("opus") || line.contains("a=fmtp:111") { print("  SDP: \(line)") }
		}
		try await receiver.setRemoteDescription(RTCSessionDescription(type: .offer, sdp: offer.sdp))
		let answer = try await receiver.answer(for: RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil))
		try await receiver.setLocalDescription(answer)
		if ProcessInfo.processInfo.environment["DUMP_SDP"] != nil {
			var inAudio = false
			for line in answer.sdp.components(separatedBy: "\r\n") {
				if line.hasPrefix("m=") { inAudio = line.hasPrefix("m=audio") }
				if inAudio && (line.hasPrefix("a=rtpmap") || line.hasPrefix("a=fmtp") || line.hasPrefix("m=")) { print("  ANSWER: \(line)") }
			}
		}
		try await peer.setRemoteAnswer(SessionDescription(type: .answer, sdp: answer.sdp))
		for c in await candidates.drain() {
			Task { try? await receiver.add(RTCIceCandidate(sdp: c.candidate, sdpMLineIndex: Int32(c.sdpMLineIndex ?? 0), sdpMid: c.sdpMid)) }
		}
	} catch {
		print("FAIL: negotiation: \(error)")
		return nil
	}

	let device = engine.audioDevice
	if legacy.buffering { device.useLegacyBufferingForComparison() }
	if legacy.frameCount { device.useLegacyFrameCountForComparison() }
	let producer = SineProducer(profile: profile) { samples, frames in
		samples.withUnsafeBufferPointer { device.pushInterleavedInt16($0.baseAddress!, frameCount: UInt(frames), channels: 2) }
	}
	producer.start()
	if ProcessInfo.processInfo.environment["TRACE_STATS"] != nil {
		for step in 0..<Int((seconds + 1.5) * 4) {
			try? await Task.sleep(for: .milliseconds(250))
			let sent = await peer.audioDebugStats()
			let received: String = await withCheckedContinuation { cont in
				receiver.statistics { report in
					var parts: [String] = []
					for (_, stat) in report.statistics where stat.type == "inbound-rtp" && (stat.values["kind"] as? String) == "audio" {
						for key in ["packetsReceived", "concealedSamples", "silentConcealedSamples", "totalSamplesReceived", "jitterBufferDelay"] {
							if let v = stat.values[key] { parts.append("\(key.prefix(14))=\(v)") }
						}
					}
					cont.resume(returning: parts.joined(separator: " "))
				}
			}
			print(String(format: "  t=%.2f ", Double(step + 1) * 0.25) + sent.components(separatedBy: " ").filter { $0.hasPrefix("packetsSent") }.joined() + " | " + received)
		}
	}
	try? await Task.sleep(for: .seconds(seconds + 1.5))
	producer.stop()
	try? await Task.sleep(for: .milliseconds(600))
	let recorded = recorder.recordedSamples
	let counters = device.diagnosticsSummary
	let senderStats = await peer.audioDebugStats()
	let receiverStats: String = await withCheckedContinuation { cont in
		receiver.statistics { report in
			var parts: [String] = []
			for (_, stat) in report.statistics where stat.type == "inbound-rtp" && (stat.values["kind"] as? String) == "audio" {
				for key in ["packetsReceived", "packetsLost", "packetsDiscarded", "concealedSamples", "silentConcealedSamples", "concealmentEvents", "insertedSamplesForDeceleration", "removedSamplesForAcceleration", "jitterBufferTargetDelay", "jitterBufferDelay", "jitterBufferEmittedCount", "jitterBufferMinimumDelay", "jitter", "totalSamplesReceived", "audioLevel"] {
					if let v = stat.values[key] { parts.append("\(key)=\(v)") }
				}
			}
			cont.resume(returning: parts.joined(separator: " "))
		}
	}
	peer.close()
	receiver.close()
	print("  sender: delivered \(device.deliveredFrames) frames; \(senderStats)")
	print("  receiver: \(receiverStats)")
	print("  device counters: \(counters) | producer max gap \(Int(producer.maxGapMs)) ms")
	if let path = ProcessInfo.processInfo.environment["AUDIO_DUMP"] {
		try? recorded.write(to: URL(fileURLWithPath: path + "-\(profile.name).raw"))
	}
	return analyzeSine(recorded)
}

@MainActor
func runAudioSuite(arguments: [String]) async -> Bool {
	let seconds = arguments.firstIndex(of: "--seconds").flatMap { Double(arguments[$0 + 1]) } ?? 10
	let processing = arguments.contains("--legacy-processing")
	let legacy = (buffering: arguments.contains("--legacy-buffering"), frameCount: arguments.contains("--legacy-framecount"))
	let wanted = arguments.firstIndex(of: "--profile").map { arguments[$0 + 1] }
	var ok = true
	var profiles = SineProfile.all
	if let value = wanted, value.hasPrefix("pause-"), let ms = Int(value.dropFirst(6).dropLast(2)) { profiles = [.pause(ms / 10)] }
	if let index = arguments.firstIndex(of: "--replay"), let replay = SineProfile.replay(path: arguments[index + 1]) { profiles = [replay] }
	for profile in profiles where wanted == nil || profile.name.hasPrefix(wanted!) {
		print("AUDIO \(profile.name) | audio processing: \(processing ? "ON(0.2.1)" : "off") buffering: \(legacy.buffering ? "0.2.1" : "new") frameCount: \(legacy.frameCount ? "0.2.1(bug)" : "fixed") | \(Int(seconds)) s")
		guard let analysis = await runAudioTest(profile: profile, seconds: seconds, processing: processing, legacy: legacy) else {
			print("  FAIL: no tone received")
			ok = false
			continue
		}
		print("  \(analysis.summary)")
	}
	return ok
}

// MARK: - Dispositivo aislado (sin libwebrtc)

final class ChunkSink: @unchecked Sendable {
	private let lock = NSLock()
	private var samples: [Int16] = []
	func append(_ pointer: UnsafePointer<Int16>, frames: Int) {
		lock.withLock { samples.append(contentsOf: UnsafeBufferPointer(start: pointer, count: frames * 2)) }
	}
	var all: [Int16] { lock.withLock { samples } }
}

struct DeviceStreamAnalysis {
	var seconds: Double
	var zeroRuns: Int
	var discontinuities: Int

	var summary: String {
		String(format: "output %.1fs | digital-silence gaps inside the tone=%d | waveform discontinuities=%d", seconds, zeroRuns, discontinuities)
	}
}

/// Analiza lo que el dispositivo entrega a libwebrtc (canal izquierdo): sin
/// codec de por medio, asi que cualquier hueco o salto es del buffer.
func analyzeDeviceStream(_ stream: [Int16]) -> DeviceStreamAnalysis? {
	let left = stride(from: 0, to: stream.count, by: 2).map { Double(stream[$0]) }
	guard let first = left.firstIndex(where: { abs($0) > 500 }), let last = left.lastIndex(where: { abs($0) > 500 })
	else { return nil }
	let from = first + 24_000
	let to = last - 4_800
	guard to - from > 48_000 else { return nil }
	let x = Array(left[from..<to])

	var zeroRuns = 0
	var run = 0
	for value in x {
		if value == 0 {
			run += 1
			if run == 6 { zeroRuns += 1 }
		} else {
			run = 0
		}
	}
	let c = 2 * cos(2 * .pi * sineFrequency / 48000)
	var discontinuities = 0
	var lastSpike = -10_000
	for n in 2..<x.count {
		if abs(x[n] - c * x[n - 1] + x[n - 2]) > 0.05 * sineAmplitude {
			if n - lastSpike > 96 { discontinuities += 1 }
			lastSpike = n
		}
	}
	return DeviceStreamAnalysis(seconds: Double(x.count) / 48000, zeroRuns: zeroRuns, discontinuities: discontinuities)
}

@MainActor
func runDeviceSuite(arguments: [String]) async -> Bool {
	let seconds = arguments.firstIndex(of: "--seconds").flatMap { Double(arguments[$0 + 1]) } ?? 10
	let legacy = arguments.contains("--legacy")
	var ok = true
	var profiles = [SineProfile.steady, .sck, .sckDrift, .sckSlow, .sckFast, .sckStall]
	if let index = arguments.firstIndex(of: "--replay"), let replay = SineProfile.replay(path: arguments[index + 1]) { profiles = [replay] }
	for profile in profiles {
		let device = KGMSystemAudioDevice()
		if legacy { device.useLegacyBufferingForComparison() }
		let sink = ChunkSink()
		device.startStandalone(tap: { @Sendable pointer, frames in sink.append(pointer, frames: Int(frames)) })
		let producer = SineProducer(profile: profile) { samples, frames in
			samples.withUnsafeBufferPointer { device.pushInterleavedInt16($0.baseAddress!, frameCount: UInt(frames), channels: 2) }
		}
		producer.start()
		try? await Task.sleep(for: .seconds(seconds + 1))
		producer.stop()
		try? await Task.sleep(for: .milliseconds(200))
		let underrunsDuringRun = device.underruns
		device.stopStandalone()
		print("DEVICE \(profile.name) | \(legacy ? "0.2.1 buffering (legacy)" : "jitter buffer") | \(Int(seconds)) s")
		print("  counters: \(device.diagnosticsSummary) | producer max gap \(Int(producer.maxGapMs)) ms")
		if let analysis = analyzeDeviceStream(sink.all) {
			print("  \(analysis.summary) | underruns=\(underrunsDuringRun)")
		} else {
			print("  FAIL: no tone")
			ok = false
		}
	}
	return ok
}

// MARK: - Dispositivos de entrada

import AVFoundation

/// Lista las entradas de CoreAudio y, si el permiso de microfono ya esta
/// concedido a este proceso, captura unos segundos de la indicada.
@MainActor
func runInputDeviceCheck(arguments: [String]) async -> Bool {
	let devices = AudioInputDevices.list()
	print("input devices (\(devices.count)): \(devices.map { "\($0.name) [\($0.uid)]" }.joined(separator: ", "))")
	guard let index = arguments.firstIndex(of: "--input-devices"), arguments.count > index + 1 else { return true }
	let wanted = arguments[index + 1]
	guard let device = devices.first(where: { $0.name.localizedCaseInsensitiveContains(wanted) }) else {
		print("device \"\(wanted)\" not found")
		return false
	}
	guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
		print("SKIP capture: microphone access is not granted to this process (status \(AVCaptureDevice.authorizationStatus(for: .audio).rawValue)); not prompting")
		return true
	}
	let sink = MediaSink()
	let engine = MediaEngine(settings: QualitySettings(), canvasWidth: 1280, canvasHeight: 720)
	sink.bind(engine)
	let capture = AudioInputCapture(sink: sink)
	do {
		try await capture.start(deviceUID: device.uid, deviceName: device.name)
		try await Task.sleep(for: .seconds(3))
		let buffered = engine.audioDevice.bufferedFrames
		print("device native rate: \(capture.inputSampleRate) Hz -> converted to 48000 Hz stereo")
		capture.stop()
		print("buffered in the ring after 3 s: \(buffered) frames")
		print("captured from \(device.name): \(capture.receivedFrames) frames in 3 s (\(engine.audioDevice.diagnosticsSummary))")
		return true
	} catch {
		print("FAIL: \(error)")
		return false
	}
}
