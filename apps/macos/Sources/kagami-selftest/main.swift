import AudioToolbox
import CoreVideo
import Foundation
import KagamiAudioBridge
import KagamiCore
import KagamiMedia
import KagamiVirtualDisplay
import CoreMedia
@preconcurrency import ScreenCaptureKit
@preconcurrency import WebRTC

// Emisor real (MediaEngine + MirrorPeer) -> receptor libwebrtc en el mismo
// proceso. Frames NV12 y seno sinteticos. Verifica: codec negociado,
// encoder, resolucion fija, bitrate, y que el audio inyectado llega.

final class ReceiverObserver: NSObject, RTCPeerConnectionDelegate, @unchecked Sendable {
	var onCandidate: (@Sendable (RTCIceCandidate) -> Void)?
	func peerConnection(_ p: RTCPeerConnection, didChange s: RTCSignalingState) {}
	func peerConnection(_ p: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
	func peerConnection(_ p: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
	func peerConnectionShouldNegotiate(_ p: RTCPeerConnection) {}
	func peerConnection(_ p: RTCPeerConnection, didChange s: RTCIceConnectionState) {}
	func peerConnection(_ p: RTCPeerConnection, didChange s: RTCIceGatheringState) {}
	func peerConnection(_ p: RTCPeerConnection, didGenerate c: RTCIceCandidate) { onCandidate?(c) }
	func peerConnection(_ p: RTCPeerConnection, didRemove c: [RTCIceCandidate]) {}
	func peerConnection(_ p: RTCPeerConnection, didOpen d: RTCDataChannel) {}
}

func makeFrame(_ pool: CVPixelBufferPool, tick: Int) -> CVPixelBuffer? {
	var buffer: CVPixelBuffer?
	guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess, let buffer else { return nil }
	CVPixelBufferLockBaseAddress(buffer, [])
	defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
	let height = CVPixelBufferGetHeightOfPlane(buffer, 0)
	let width = CVPixelBufferGetWidthOfPlane(buffer, 0)
	let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
	let y = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)!.assumingMemoryBound(to: UInt8.self)
	for row in 0..<height {
		for col in 0..<width {
			y[row * stride + col] = UInt8(truncatingIfNeeded: (col + row / 2 + tick * 7) / 4)
		}
	}
	let uv = CVPixelBufferGetBaseAddressOfPlane(buffer, 1)!
	memset(uv, 128, CVPixelBufferGetBytesPerRowOfPlane(buffer, 1) * CVPixelBufferGetHeightOfPlane(buffer, 1))
	return buffer
}

@MainActor
func runCase(codec: VideoCodecChoice) async -> Bool {
	var settings = QualitySettings()
	settings.codec = codec
	settings.mode = .movie
	let engine = MediaEngine(settings: settings, canvasWidth: 1920, canvasHeight: 1080)

	let receiverFactory = RTCPeerConnectionFactory(
		encoderFactory: RTCDefaultVideoEncoderFactory(), decoderFactory: RTCDefaultVideoDecoderFactory())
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
		onCandidate: { c in Task { await candidates.add(c) } },
		onConnectionChange: { _ in })
	sender = peer

	do {
		let offer = try await peer.createOffer()
		let hasStereo = offer.sdp.contains("stereo=1")
		let videoCodecs = offer.sdp.components(separatedBy: "\r\n").filter { $0.hasPrefix("a=rtpmap:") && !$0.contains("opus") }
		print("[\(codec)] offer: stereo opus=\(hasStereo); video rtpmaps: \(videoCodecs.map { $0.components(separatedBy: " ").last ?? "" })")
		let forbidden = videoCodecs.contains { $0.contains("VP9") || $0.contains("AV1") }
		if forbidden { print("FAIL: VP9/AV1 offered"); return false }

		try await receiver.setRemoteDescription(RTCSessionDescription(type: .offer, sdp: offer.sdp))
		let answer = try await receiver.answer(for: RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil))
		try await receiver.setLocalDescription(answer)
		let answerCodecs = answer.sdp.components(separatedBy: "\r\n").filter { $0.hasPrefix("a=rtpmap:") && ($0.contains("H264") || $0.contains("VP8")) }
		if ProcessInfo.processInfo.environment["DUMP_SDP"] != nil {
			for (name, sdp) in [("OFFER", offer.sdp), ("ANSWER", answer.sdp)] {
				print("--- \(name)")
				for line in sdp.components(separatedBy: "\r\n") where line.hasPrefix("m=video") || line.hasPrefix("a=fmtp") || line.hasPrefix("a=rtpmap") { print(line) }
			}
		}
		print("[\(codec)] answer video rtpmaps: \(answerCodecs.map { $0.components(separatedBy: " ").last ?? "" })")
		try await peer.setRemoteAnswer(SessionDescription(type: .answer, sdp: answer.sdp))
		for c in await candidates.drain() {
			Task { try? await receiver.add(RTCIceCandidate(sdp: c.candidate, sdpMLineIndex: Int32(c.sdpMLineIndex ?? 0), sdpMid: c.sdpMid)) }
		}
	} catch {
		print("FAIL: negotiation: \(error)")
		return false
	}


	var pool: CVPixelBufferPool?
	let attrs: [CFString: Any] = [
		kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
		kCVPixelBufferWidthKey: 1920, kCVPixelBufferHeightKey: 1080,
		kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any],
	]
	CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &pool)
	let device = engine.audioDevice
	let sink = MediaSink()
	sink.bind(engine)

	let frames = (0..<8).compactMap { makeFrame(pool!, tick: $0 * 40) }
	let feeder = Feeder(frames: frames, sink: sink)
	feeder.start()

	try? await Task.sleep(for: .seconds(4))
	_ = await peer.stats()
	// ICE restart sobre la misma PeerConnection: el flujo debe seguir.
	do {
		let restart = try await peer.createRestartOffer()
		try await receiver.setRemoteDescription(RTCSessionDescription(type: .offer, sdp: restart.sdp))
		let answer = try await receiver.answer(for: RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil))
		try await receiver.setLocalDescription(answer)
		try await peer.setRemoteAnswer(SessionDescription(type: .answer, sdp: answer.sdp))
		print("[\(codec)] ice restart renegotiated")
	} catch {
		print("FAIL: ice restart: \(error)")
		return false
	}
	try? await Task.sleep(for: .seconds(4))
	let stats = await peer.stats()
	feeder.stop()

	let received: (frames: Int, width: Int, height: Int, energy: Double, audioBytes: Int) = await withCheckedContinuation { cont in
		receiver.statistics { report in
			var frames = 0, w = 0, h = 0, audioBytes = 0
			var energy = 0.0
			for (_, s) in report.statistics where s.type == "inbound-rtp" {
				if (s.values["kind"] as? String) == "video" {
					frames = (s.values["framesDecoded"] as? NSNumber)?.intValue ?? 0
					w = (s.values["frameWidth"] as? NSNumber)?.intValue ?? 0
					h = (s.values["frameHeight"] as? NSNumber)?.intValue ?? 0
				} else {
					energy = (s.values["totalAudioEnergy"] as? NSNumber)?.doubleValue ?? 0
					audioBytes = (s.values["bytesReceived"] as? NSNumber)?.intValue ?? 0
				}
			}
			cont.resume(returning: (frames, w, h, energy, audioBytes))
		}
	}
	print("[\(codec)] send codecs: \(peer.sendCodecs)")
	print("[\(codec)] sender: \(stats.summary), limitation=\(stats.limitationReason)")
	print("[\(codec)] receiver: decoded=\(received.frames) \(received.width)x\(received.height) audioBytes=\(received.audioBytes) audioEnergy=\(received.energy)")
	print("[\(codec)] audio frames delivered to libwebrtc: \(device.deliveredFrames)")
	peer.close()
	receiver.close()
	let expectedEncoder = codec == .h264 ? stats.encoder.contains("VideoToolbox") : stats.encoder.lowercased().contains("libvpx")
	let ok = stats.codec.lowercased() == codec.rawValue && expectedEncoder && stats.fps > 20 &&
		received.frames > 30 && received.width == 1920 && received.height == 1080 && received.energy > 0
	print(ok ? "[\(codec)] PASS" : "[\(codec)] FAIL")
	return ok
}

// Fuera del MainActor: los timers corren en hilos de fondo.
final class Feeder: @unchecked Sendable {
	private let frames: [CVPixelBuffer]
	private let sink: MediaSink
	private let frameTimer = DispatchSource.makeTimerSource(queue: .global(qos: .userInteractive))
	private let audioTimer = DispatchSource.makeTimerSource(queue: .global(qos: .userInteractive))
	private var tick = 0
	private var phase = 0.0
	private let audioProfile: SineProfile?
	private var producer: SineProducer?

	init(frames: [CVPixelBuffer], sink: MediaSink, audioProfile: SineProfile? = nil) {
		self.frames = frames
		self.sink = sink
		self.audioProfile = audioProfile
	}

	func start() {
		frameTimer.schedule(deadline: .now(), repeating: .milliseconds(33))
		frameTimer.setEventHandler { [self] in
			tick += 1
			sink.pushVideo(frames[tick % frames.count], timestampNs: Int64(DispatchTime.now().uptimeNanoseconds))
		}
		frameTimer.resume()
		if let audioProfile {
			producer = SineProducer(profile: audioProfile) { [sink] samples, _ in sink.pushAudio(samples) }
			producer?.start()
			return
		}
		audioTimer.schedule(deadline: .now(), repeating: .milliseconds(10))
		audioTimer.setEventHandler { [self] in
			var samples = [Int16](repeating: 0, count: 480 * 2)
			for i in 0..<480 {
				let v = Int16(sin(phase) * 3000)
				phase += 2 * .pi * 440 / 48000
				samples[i * 2] = v
				samples[i * 2 + 1] = v
			}
			sink.pushAudio(samples)
		}
		audioTimer.resume()
	}

	func stop() {
		frameTimer.cancel()
		if let producer { producer.stop() } else { audioTimer.cancel() }
	}
}

actor CandidateBox {
	private var items: [ICECandidate] = []
	func add(_ c: ICECandidate) { items.append(c) }
	func drain() -> [ICECandidate] { defer { items = [] }; return items }
}

if ProcessInfo.processInfo.environment["RTC_LOG"] != nil {
	let logger = RTCCallbackLogger()
	logger.severity = .info
	logger.start { message in
		let m = message.lowercased()
		if m.contains("h264") || m.contains("videotoolbox") || m.contains("encoder") || m.contains("fallback") { print("RTC:", message.trimmingCharacters(in: .newlines)) }
	}
	_ = Unmanaged.passRetained(logger)
}
// --room <server-url> <code> [h264|vp8] [segundos]: SenderSession REAL contra
// un server real y una pantalla real (la web en un navegador), con frames
// sinteticos en lugar de ScreenCaptureKit.
let args = CommandLine.arguments

// --virtual-display: crea la pantalla virtual, la localiza en SCShareableContent
// por displayID, captura unos frames y la libera.
final class FrameCounter: NSObject, SCStreamOutput, @unchecked Sendable {
	private let lock = NSLock()
	private var frames = 0
	private var size = (0, 0)
	var snapshot: (frames: Int, width: Int, height: Int) { lock.withLock { (frames, size.0, size.1) } }
	func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
		guard type == .screen, sb.isValid,
			let attachments = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
			let raw = attachments.first?[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete,
			let buffer = sb.imageBuffer
		else { return }
		lock.withLock {
			frames += 1
			size = (CVPixelBufferGetWidth(buffer), CVPixelBufferGetHeight(buffer))
		}
	}
}

@MainActor
func runVirtualDisplayCheck() async {
	print("VirtualDisplay.isSupported = \(VirtualDisplay.isSupported)")
	guard VirtualDisplay.isSupported else { print("SKIP: not supported on this macOS"); exit(0) }
	guard CGPreflightScreenCaptureAccess() else { print("SKIP: no Screen Recording permission"); exit(0) }
	do {
		var display: VirtualDisplay? = try VirtualDisplay(config: VirtualDisplayConfig(width: 1920, height: 1080, refreshRate: 60, hiDPI: false, name: "kagami-selftest"))
		let id = display!.displayID
		print("created virtual display id=\(id)")
		let filter = try await ShareableDisplays.filter(for: id, retries: 10)
		print("found SCDisplay by displayID, filter style=\(filter.style.rawValue)")
		let counter = FrameCounter()
		let config = SCStreamConfiguration()
		config.width = 1920
		config.height = 1080
		config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
		config.minimumFrameInterval = CMTime(value: 1, timescale: 30)
		let stream = SCStream(filter: filter, configuration: config, delegate: nil)
		try stream.addStreamOutput(counter, type: .screen, sampleHandlerQueue: .global())
		try await stream.startCapture()
		try await Task.sleep(for: .seconds(3))
		try await stream.stopCapture()
		let result = counter.snapshot
		print("captured frames=\(result.frames) size=\(result.width)x\(result.height)")
		display = nil
		try await Task.sleep(for: .seconds(1))
		let stillThere = (try? await SCShareableContent.current.displays.contains { $0.displayID == id }) ?? false
		print("released; display still listed: \(stillThere)")
		let ok = result.frames > 0 && result.width == 1920 && result.height == 1080 && !stillThere
		print(ok ? "VDISPLAY PASS" : "VDISPLAY FAIL")
		exit(ok ? 0 : 1)
	} catch {
		print("VDISPLAY FAIL: \(error)")
		exit(1)
	}
}

if args.contains("--virtual-display") { await runVirtualDisplayCheck() }

if let roomIndex = args.firstIndex(of: "--room"), args.count > roomIndex + 2 {
	let server = args[roomIndex + 1]
	let code = args[roomIndex + 2]
	let codecName = args.count > roomIndex + 3 ? args[roomIndex + 3] : "h264"
	let seconds = args.count > roomIndex + 4 ? Int(args[roomIndex + 4]) ?? 12 : 12
	let session = SenderSession(defaults: UserDefaults(suiteName: "kagami-selftest-\(UUID().uuidString)")!)
	session.settings.codec = codecName == "vp8" ? .vp8 : .h264
	nonisolated(unsafe) var feeder: Feeder?
	let realCapture = args.contains("--real-capture")
	if !realCapture { session.syntheticMediaSource = { sink, width, height in
		feeder?.stop()
		var pool: CVPixelBufferPool?
		let attrs: [CFString: Any] = [
			kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
			kCVPixelBufferWidthKey: width, kCVPixelBufferHeightKey: height,
			kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any],
		]
		CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &pool)
		let frames = (0..<8).compactMap { makeFrame(pool!, tick: $0 * 40) }
		var audioProfile: SineProfile?
		if let index = args.firstIndex(of: "--audio-profile") {
			audioProfile = SineProfile.all.first { $0.name.hasPrefix(args[index + 1]) }
			if let replay = args.firstIndex(of: "--replay") { audioProfile = SineProfile.replay(path: args[replay + 1]) }
		}
		if args.contains("--legacy-buffering") { sink.audioDevice?.useLegacyBufferingForComparison() }
		if args.contains("--legacy-framecount") { sink.audioDevice?.useLegacyFrameCountForComparison() }
		feeder = Feeder(frames: frames, sink: sink, audioProfile: audioProfile)
		feeder?.start()
	} }
	if args.contains("--extra-screen") {
		session.setExtraScreen(true)
		print("extra screen on=\(session.isExtraScreenOn) source=\(session.source) notice=\(String(describing: session.notice))")
	}
	let dropAt = args.firstIndex(of: "--drop-at").flatMap { Int(args[$0 + 1]) }
	// --switch-resolution-at N <720p|1080p|native>: cambia la resolucion en vivo.
	let switchAt = args.firstIndex(of: "--switch-resolution-at").flatMap { Int(args[$0 + 1]) }
	let switchTo: ResolutionPreset = {
		guard let index = args.firstIndex(of: "--switch-resolution-at"), args.count > index + 2 else { return .p720 }
		switch args[index + 2] {
		case "1080p": return .p1080
		case "native": return .nativeCapped
		default: return .p720
		}
	}()
	// --switch-codec-at N <h264|vp8>
	let codecAt = args.firstIndex(of: "--switch-codec-at").flatMap { Int(args[$0 + 1]) }
	let codecTo: VideoCodecChoice = args.firstIndex(of: "--switch-codec-at").map { args[$0 + 2] == "vp8" ? .vp8 : .h264 } ?? .vp8
	// --aspect-at N <auto|expanded|16:9|4:3|21:9> (con --real-capture)
	let aspectAt = args.firstIndex(of: "--aspect-at").flatMap { Int(args[$0 + 1]) }
	let aspectTo = args.firstIndex(of: "--aspect-at").flatMap { AspectMode(rawValue: args[$0 + 2]) } ?? .auto
	// --aspect-sweep <fichero>: recorre los cinco modos y anota cada uno en el
	// fichero marcador cuando ya esta aplicado (la tele saca una captura).
	let sweepMarker = args.firstIndex(of: "--aspect-sweep").map { args[$0 + 1] }
	// --mute-local: arranca con "silenciar en este Mac"; --mute-toggle-at N lo
	// apaga a los N s y lo vuelve a encender a los N+3 s (en vivo).
	if args.contains("--mute-local") { session.settings.muteLocalAudio = true }
	let muteToggleAt = args.firstIndex(of: "--mute-toggle-at").flatMap { Int(args[$0 + 1]) }
	let tapsBeforeRoom = hardwareObjects(kAudioHardwarePropertyTapList).count
	session.connect(code: code, serverURL: server)
	if let sweepMarker {
		while session.phase != .sharing(code: code) { try? await Task.sleep(for: .milliseconds(200)) }
		try? await Task.sleep(for: .seconds(3))
		for mode in AspectMode.allCases {
			session.settings.aspect = mode
			try? await Task.sleep(for: .seconds(3))
			print("-- aspect \(mode.rawValue) applied; stats=\(session.stats.summary)")
			try? "\(mode.rawValue)".write(toFile: sweepMarker, atomically: true, encoding: .utf8)
			try? await Task.sleep(for: .seconds(2))
		}
	}
	for second in 0..<seconds {
		if second == switchAt {
			print("-- switching resolution to \(switchTo) while sharing")
			session.settings.resolution = switchTo
		}
		if second == codecAt {
			print("-- switching codec to \(codecTo) while sharing")
			session.settings.codec = codecTo
		}
		if second == aspectAt {
			print("-- switching aspect to \(aspectTo.rawValue) while sharing")
			session.settings.aspect = aspectTo
		}
		if let muteToggleAt, second == muteToggleAt {
			print("-- turning mute off while sharing")
			session.settings.muteLocalAudio = false
		}
		if let muteToggleAt, second == muteToggleAt + 3 {
			print("-- turning mute on while sharing")
			session.settings.muteLocalAudio = true
		}
		if second == dropAt {
			print("-- dropping the signaling socket abnormally")
			session.simulateSignalingDrop()
		}
		try? await Task.sleep(for: .seconds(1))
		let tapInfo = args.contains("--mute-local") ? " muted=\(session.isLocalAudioMuted) taps=\(hardwareObjects(kAudioHardwarePropertyTapList).count) notice=\(String(describing: session.notice))" : ""
		print("t=\(second + 1)s phase=\(session.phase) stats=\(session.stats.summary)\(tapInfo)")
	}
	let sharing = session.phase == .sharing(code: code)
	feeder?.stop()
	session.setExtraScreen(false)
	session.stop()
	try? await Task.sleep(for: .seconds(1))
	let tapsAfterRoom = hardwareObjects(kAudioHardwarePropertyTapList).count
	let tapClean = tapsAfterRoom == tapsBeforeRoom && !session.isLocalAudioMuted
	if args.contains("--mute-local") { print("after stop: muted=\(session.isLocalAudioMuted) taps \(tapsBeforeRoom) -> \(tapsAfterRoom)") }
	print(sharing && tapClean ? "ROOM PASS: sharing" : "ROOM FAIL: phase=\(session.phase) tapClean=\(tapClean)")
	exit(sharing && tapClean ? 0 : 1)
}

if let index = args.firstIndex(of: "--analyze-raw") {
	let data = (try? Data(contentsOf: URL(fileURLWithPath: args[index + 1]))) ?? Data()
	if let analysis = analyzeSine(data, skipSeconds: 2.0) {
		print("RECEIVED(real TV page): \(analysis.summary)")
		exit(0)
	}
	print("RECEIVED(real TV page): no tone found (\(data.count) bytes)")
	exit(1)
}
if args.contains("--cursor-test") { exit(await runCursorTest() ? 0 : 1) }
if args.contains("--tap-test") { exit(await runTapTest(arguments: args) ? 0 : 1) }
if args.contains("--input-devices") { exit(await runInputDeviceCheck(arguments: args) ? 0 : 1) }
if args.contains("--sck-audio-trace") {
	let seconds = args.firstIndex(of: "--seconds").flatMap { Double(args[$0 + 1]) } ?? 8
	exit(await runSCKAudioTrace(seconds: seconds) ? 0 : 1)
}
if args.contains("--device-test") { exit(await runDeviceSuite(arguments: args) ? 0 : 1) }
if args.contains("--audio-test") { exit(await runAudioSuite(arguments: args) ? 0 : 1) }

let results = await [runCase(codec: .h264), runCase(codec: .vp8)]
exit(results.allSatisfy { $0 } ? 0 : 1)
