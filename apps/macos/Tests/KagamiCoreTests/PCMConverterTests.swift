import Foundation
import Testing

@testable import KagamiCore

@Suite struct PCMConverterTests {
	private func sine(_ count: Int, frequency: Double = 440, rate: Double = 48000, offset: Int = 0) -> [Float] {
		(0..<count).map { Float(sin(2 * .pi * frequency * Double(offset + $0) / rate) * 0.5) }
	}

	private func convert(
		_ converter: inout PCMConverter, planes: [[Float]], frames: Int
	) -> [Int16] {
		let storage = planes
		var buffers: [UnsafeRawBufferPointer] = []
		var result: [Int16] = []
		func recurse(_ index: Int) {
			if index == storage.count {
				result = converter.convert(planes: buffers, frames: frames)
				return
			}
			storage[index].withUnsafeBytes { raw in
				buffers.append(raw)
				recurse(index + 1)
			}
		}
		recurse(0)
		return result
	}

	@Test func nonInterleavedFloatStereoFromScreenCaptureKit() {
		var converter = PCMConverter(
			layout: PCMLayout(sampleRate: 48000, channels: 2, isFloat: true, isNonInterleaved: true, bitsPerChannel: 32))
		let left = sine(480)
		let right = sine(480, frequency: 880)
		let out = convert(&converter, planes: [left, right], frames: 480)
		#expect(out.count == 960)
		for frame in [0, 7, 100, 479] {
			#expect(out[frame * 2] == Int16((left[frame] * 32767).rounded()))
			#expect(out[frame * 2 + 1] == Int16((right[frame] * 32767).rounded()))
		}
	}

	@Test func interleavedFloat() {
		var converter = PCMConverter(
			layout: PCMLayout(sampleRate: 48000, channels: 2, isFloat: true, isNonInterleaved: false, bitsPerChannel: 32))
		var interleaved: [Float] = []
		for i in 0..<100 { interleaved += [Float(i) / 200, -Float(i) / 200] }
		let out = convert(&converter, planes: [interleaved], frames: 100)
		#expect(out.count == 200)
		#expect(out[2 * 50] > 0 && out[2 * 50 + 1] < 0)
	}

	@Test func monoIsDuplicatedIntoBothChannels() {
		var converter = PCMConverter(
			layout: PCMLayout(sampleRate: 48000, channels: 1, isFloat: true, isNonInterleaved: false, bitsPerChannel: 32))
		let out = convert(&converter, planes: [sine(240)], frames: 240)
		#expect(out.count == 480)
		for frame in 0..<240 { #expect(out[frame * 2] == out[frame * 2 + 1]) }
	}

	@Test func int16Interleaved() {
		var converter = PCMConverter(
			layout: PCMLayout(sampleRate: 48000, channels: 2, isFloat: false, isNonInterleaved: false, bitsPerChannel: 16))
		let samples: [Int16] = [1000, -1000, 2000, -2000]
		let out = samples.withUnsafeBytes { converter.convert(planes: [$0], frames: 2) }
		#expect(out == samples)
	}

	@Test func clipsAndSanitizesOutOfRangeFloats() {
		var converter = PCMConverter(
			layout: PCMLayout(sampleRate: 48000, channels: 1, isFloat: true, isNonInterleaved: false, bitsPerChannel: 32))
		let out = convert(&converter, planes: [[2.0, -3.0, .nan, .infinity]], frames: 4)
		#expect(out == [32767, 32767, -32767, -32767, 0, 0, 0, 0])
	}

	@Test func resamples44100To48000KeepingThePitchAcrossBlocks() {
		var converter = PCMConverter(
			layout: PCMLayout(sampleRate: 44100, channels: 1, isFloat: true, isNonInterleaved: false, bitsPerChannel: 32))
		#expect(converter.needsResampling)
		var output: [Int16] = []
		var offset = 0
		// Bloques de tamaño irregular: la fase fraccionaria tiene que continuar.
		for size in [441, 1000, 313, 2205, 1024] {
			output += convert(&converter, planes: [sine(size, rate: 44100, offset: offset)], frames: size)
			offset += size
		}
		let frames = output.count / 2
		let expected = Double(offset) * 48000 / 44100
		#expect(abs(Double(frames) - expected) < 4)
		let left = stride(from: 0, to: output.count, by: 2).map { output[$0] }
		let crossings = (1..<left.count).filter { left[$0 - 1] < 0 && left[$0] >= 0 }
		let span = Double(crossings.last! - crossings.first!) / 48000
		let frequency = Double(crossings.count - 1) / span
		#expect(abs(frequency - 440) < 4)
		// Sin saltos en las uniones entre bloques (un seno suave nunca salta mas de lo que avanza).
		let maxStep = zip(left.dropFirst(), left).map { abs(Int($0) - Int($1)) }.max() ?? 0
		#expect(maxStep < 1500)
	}

	@Test func emptyOrUnsupportedInputIsHarmless() {
		var converter = PCMConverter(
			layout: PCMLayout(sampleRate: 48000, channels: 2, isFloat: true, isNonInterleaved: true, bitsPerChannel: 64))
		#expect(converter.convert(planes: [], frames: 10).isEmpty)
		#expect(convert(&converter, planes: [[0, 0]], frames: 0).isEmpty)
	}
}
