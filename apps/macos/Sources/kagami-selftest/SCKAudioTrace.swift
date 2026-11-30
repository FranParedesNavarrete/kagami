import CoreMedia
import Foundation
import KagamiCore
import KagamiMedia
@preconcurrency import ScreenCaptureKit

// Traza del audio REAL de ScreenCaptureKit: formato, tamaño y cadencia de
// los bloques, y deriva del reloj de la fuente frente al del sistema.

final class AudioTraceOutput: NSObject, SCStreamOutput, @unchecked Sendable {
	private let lock = NSLock()
	private(set) var arrivals: [(timeNs: UInt64, frames: Int, pts: Double)] = []
	private(set) var asbd: AudioStreamBasicDescription?
	private(set) var pcm: [Int16] = []
	private var converter: PCMConverter?

	func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
		guard type == .audio, sampleBuffer.isValid, let format = sampleBuffer.formatDescription?.audioStreamBasicDescription
		else { return }
		let now = DispatchTime.now().uptimeNanoseconds
		lock.withLock {
			if asbd == nil {
				asbd = format
				converter = PCMConverter(layout: PCMLayout(format))
			}
			arrivals.append((now, sampleBuffer.numSamples, CMTimeGetSeconds(sampleBuffer.presentationTimeStamp)))
		}
		if var converter = lock.withLock({ self.converter }) {
			let out = (try? sampleBuffer.withAudioBufferList { list, _ in converter.convert(list) }) ?? []
			lock.withLock {
				self.converter = converter
				pcm.append(contentsOf: out)
			}
		}
	}
}

@MainActor
func runSCKAudioTrace(seconds: Double) async -> Bool {
	guard CGPreflightScreenCaptureAccess() else {
		print("SKIP: no Screen Recording permission for this process")
		return true
	}
	do {
		let filter = try await ShareableDisplays.filter(for: CGMainDisplayID())
		let configuration = SCStreamConfiguration()
		configuration.width = 640
		configuration.height = 360
		configuration.capturesAudio = true
		configuration.excludesCurrentProcessAudio = true
		configuration.sampleRate = 48000
		configuration.channelCount = 2
		configuration.minimumFrameInterval = CMTime(value: 1, timescale: 5)
		let output = AudioTraceOutput()
		let stream = SCStream(filter: filter, configuration: configuration, delegate: nil)
		try stream.addStreamOutput(output, type: .audio, sampleHandlerQueue: DispatchQueue(label: "sck-audio-trace", qos: .userInteractive))
		try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: DispatchQueue(label: "sck-video-trace"))
		try await stream.startCapture()
		try await Task.sleep(for: .seconds(seconds))
		try await stream.stopCapture()
		let arrivals = output.arrivals
		guard let format = output.asbd, arrivals.count > 4 else {
			print("no audio buffers arrived (\(arrivals.count)); is anything playing?")
			return false
		}
		print(String(
			format: "ASBD: %.0f Hz, %d ch, flags=0x%x (float=%d nonInterleaved=%d), bitsPerChannel=%d, bytesPerFrame=%d, formatID=%08x",
			format.mSampleRate, format.mChannelsPerFrame, format.mFormatFlags,
			format.mFormatFlags & kAudioFormatFlagIsFloat != 0 ? 1 : 0,
			format.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0 ? 1 : 0,
			format.mBitsPerChannel, format.mBytesPerFrame, format.mFormatID))
		let sizes = arrivals.map(\.frames)
		let intervals = zip(arrivals.dropFirst(), arrivals).map { Double($0.timeNs - $1.timeNs) / 1e6 }
		let sortedIntervals = intervals.sorted()
		let totalFrames = sizes.reduce(0, +)
		let wall = Double(arrivals.last!.timeNs - arrivals.first!.timeNs) / 1e9
		let sourceSpan = arrivals.last!.pts - arrivals.first!.pts
		print("buffers=\(arrivals.count) frames per buffer: min=\(sizes.min()!) max=\(sizes.max()!) distinct=\(Set(sizes).count) (\(Set(sizes).sorted().prefix(6)))")
		print(String(
			format: "arrival interval ms: min=%.1f p50=%.1f p95=%.1f max=%.1f | frames/wall-second=%.0f | source clock vs wall: %.4f s per s",
			sortedIntervals.first!, sortedIntervals[sortedIntervals.count / 2], sortedIntervals[sortedIntervals.count * 95 / 100],
			sortedIntervals.last!, Double(totalFrames - sizes.last!) / wall, sourceSpan / wall))
		if let path = ProcessInfo.processInfo.environment["SCK_TRACE_OUT"] {
			let origin = arrivals.first!.timeNs
			let lines = arrivals.map { String(format: "%.3f %d", Double($0.timeNs - origin) / 1e6, $0.frames) }
			try? lines.joined(separator: "\n").write(toFile: path, atomically: true, encoding: .utf8)
			print("arrival trace (\(arrivals.count) buffers) written to \(path)")
		}
		if let path = ProcessInfo.processInfo.environment["SCK_PCM_OUT"] {
			try? Data(bytes: output.pcm, count: output.pcm.count * 2).write(to: URL(fileURLWithPath: path))
			print("converted PCM (\(output.pcm.count / 2) frames) written to \(path)")
		}
		return true
	} catch {
		print("FAIL: \(error)")
		return false
	}
}
