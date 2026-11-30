import Foundation
import KagamiAudioBridge
import Testing

/// Simulacion determinista (reloj virtual, sin hilos ni timers): la fuente
/// empuja a rafagas con jitter y el consumidor tira de 480 tramas cada 10 ms.
private struct RingSimulation {
	struct Arrival { var timeMs: Double; var frames: Int }

	let ring: KGMJitterRing
	private(set) var output: [Int16] = []
	private var phase = 0.0

	init(ring: KGMJitterRing) { self.ring = ring }

	/// Patron de ScreenCaptureKit medido en este Mac: bloques de 960 tramas
	/// cada ~21,3 ms con retrasos puntuales y algun par de bloques seguidos.
	static func sckArrivals(seconds: Double, rateFactor: Double = 1.0, seed: UInt64 = 7) -> [Arrival] {
		var generator = SeededGenerator(state: seed)
		var arrivals: [Arrival] = []
		var nominal = 0.0
		let interval = 960.0 / 48000.0 * 1000.0 / rateFactor
		var last = 0.0
		while nominal < seconds * 1000 {
			let jitter = Double.random(in: 0..<2.5, using: &generator) + (Int.random(in: 0..<60, using: &generator) == 0 ? 20 : 0)
			let time = max(nominal + jitter, last)
			arrivals.append(Arrival(timeMs: time, frames: 960))
			last = time
			nominal += interval
		}
		return arrivals
	}

	mutating func run(arrivals: [Arrival], seconds: Double) {
		var next = 0
		var nowMs = 0.0
		while nowMs < seconds * 1000 {
			while next < arrivals.count, arrivals[next].timeMs <= nowMs {
				push(frames: arrivals[next].frames)
				next += 1
			}
			var chunk = [Int16](repeating: 0, count: 480 * 2)
			_ = ring.popChunk(&chunk, frames: 480)
			output.append(contentsOf: chunk)
			nowMs += 10
		}
	}

	mutating func push(frames: Int) {
		var samples = [Int16](repeating: 0, count: frames * 2)
		for i in 0..<frames {
			let value = Int16(sin(phase) * 8000)
			phase += 2 * .pi * 440 / 48000
			samples[i * 2] = value
			samples[i * 2 + 1] = value
		}
		samples.withUnsafeBufferPointer { ring.pushInterleavedInt16($0.baseAddress!, frameCount: UInt(frames)) }
	}

	/// Tramos de ceros digitales dentro de lo que ya es tono (tras el arranque).
	var zeroRuns: Int {
		let left = stride(from: 0, to: output.count, by: 2).map { output[$0] }
		guard let first = left.firstIndex(where: { abs($0) > 500 }) else { return 0 }
		var runs = 0
		var run = 0
		for value in left[(first + 4800)...] {
			if value == 0 {
				run += 1
				if run == 6 { runs += 1 }
			} else {
				run = 0
			}
		}
		return runs
	}

	/// Frecuencia estimada por cruces por cero (el remuestreo no debe moverla).
	var frequency: Double {
		let left = stride(from: 0, to: output.count, by: 2).map { Double(output[$0]) }
		guard let first = left.firstIndex(where: { abs($0) > 500 }) else { return 0 }
		let body = Array(left[(first + 4800)...])
		var crossings = 0
		for i in 1..<body.count where body[i - 1] < 0 && body[i] >= 0 { crossings += 1 }
		return Double(crossings) / (Double(body.count) / 48000)
	}
}

private struct SeededGenerator: RandomNumberGenerator {
	var state: UInt64
	mutating func next() -> UInt64 {
		state = state &* 6364136223846793005 &+ 1442695040888963407
		return state
	}
}

@Suite struct JitterRingTests {
	private func makeRing(legacy: Bool = false) -> KGMJitterRing {
		KGMJitterRing(targetFrames: 2880, legacy: legacy)
	}

	@Test func waitsForTheTargetBeforeServingAudio() {
		let ring = makeRing()
		var simulation = RingSimulation(ring: ring)
		simulation.push(frames: 960)
		var chunk = [Int16](repeating: 1, count: 960)
		#expect(!ring.popChunk(&chunk, frames: 480))
		#expect(chunk.allSatisfy { $0 == 0 })
		#expect(!ring.isPrimed)

		simulation.push(frames: 960)
		simulation.push(frames: 960)
		#expect(ring.popChunk(&chunk, frames: 480))
		#expect(ring.isPrimed)
		// El silencio de espera no cuenta como corte.
		#expect(ring.underruns == 0)
		#expect(ring.silentChunks == 1)
	}

	@Test func burstySCKArrivalsNeverUnderrun() {
		let ring = makeRing()
		var simulation = RingSimulation(ring: ring)
		simulation.run(arrivals: RingSimulation.sckArrivals(seconds: 60), seconds: 60)
		#expect(ring.underruns == 0)
		#expect(ring.trims == 0)
		#expect(simulation.zeroRuns == 0)
		#expect(abs(simulation.frequency - 440) < 2)
	}

	@Test func legacyBufferingGlitchesOnTheSameArrivals() {
		// Misma entrada con un ritmo de fuente un 0,19 % lento (medido en SCK):
		// el algoritmo de la 0.2.1 se vacia y mete ceros; el nuevo no.
		let arrivals = RingSimulation.sckArrivals(seconds: 60, rateFactor: 0.9981)
		let legacy = makeRing(legacy: true)
		var legacySimulation = RingSimulation(ring: legacy)
		legacySimulation.run(arrivals: arrivals, seconds: 60)
		#expect(legacy.underruns > 5)
		#expect(legacySimulation.zeroRuns > 0)

		let modern = makeRing()
		var modernSimulation = RingSimulation(ring: modern)
		modernSimulation.run(arrivals: arrivals, seconds: 60)
		#expect(modern.underruns == 0)
		#expect(modernSimulation.zeroRuns == 0)
	}

	@Test func fastSourceIsAbsorbedWithoutTrimming() {
		let ring = makeRing()
		var simulation = RingSimulation(ring: ring)
		simulation.run(arrivals: RingSimulation.sckArrivals(seconds: 60, rateFactor: 1.0019), seconds: 60)
		#expect(ring.trims == 0)
		#expect(ring.underruns == 0)
		#expect(ring.bufferedFrames < 2880 * 4)
	}

	@Test func aStallCausesOneCutAndRecovers() {
		let ring = makeRing()
		var arrivals = RingSimulation.sckArrivals(seconds: 20)
		// Hueco de 200 ms a los 8 s: lo recuperado llega de golpe despues.
		arrivals = arrivals.map { $0.timeMs > 8000 ? RingSimulation.Arrival(timeMs: $0.timeMs + 200, frames: $0.frames) : $0 }
		var simulation = RingSimulation(ring: ring)
		simulation.run(arrivals: arrivals, seconds: 20)
		#expect(ring.underruns == 1)
		#expect(ring.isPrimed)
		let tail = simulation.output.suffix(48000)
		#expect(tail.contains { abs($0) > 4000 })
	}

	@Test func aHugeBurstIsTrimmedOnceAndCounted() {
		let ring = makeRing()
		var simulation = RingSimulation(ring: ring)
		simulation.push(frames: 2880)
		var chunk = [Int16](repeating: 0, count: 960)
		_ = ring.popChunk(&chunk, frames: 480)
		simulation.push(frames: 48000)
		_ = ring.popChunk(&chunk, frames: 480)
		#expect(ring.trims == 1)
		#expect(ring.trimmedFrames > 30000)
		#expect(ring.bufferedFrames <= 2880 * 4)
	}

	@Test func resetDoesNotCountAsAnUnderrun() {
		let ring = makeRing()
		var simulation = RingSimulation(ring: ring)
		simulation.run(arrivals: RingSimulation.sckArrivals(seconds: 2), seconds: 2)
		ring.reset()
		var chunk = [Int16](repeating: 0, count: 960)
		_ = ring.popChunk(&chunk, frames: 480)
		#expect(ring.underruns == 0)
		#expect(ring.bufferedFrames == 0)
		#expect(!ring.isPrimed)
	}

	@Test func deviceStandalonePumpKeepsAbsoluteCadence() async throws {
		let device = KGMSystemAudioDevice()
		let counter = ChunkCounter()
		device.startStandalone(tap: { @Sendable _, frames in counter.add(Int(frames)) })
		try await Task.sleep(for: .seconds(1))
		device.stopStandalone()
		// ~100 chunks de 480 tramas en un segundo, sin comprimirse.
		#expect((90...110).contains(counter.chunks))
		#expect(device.maxPumpGapMs < 40)
	}
}

private final class ChunkCounter: @unchecked Sendable {
	private let lock = NSLock()
	private var count = 0
	func add(_ frames: Int) { lock.withLock { count += 1 } }
	var chunks: Int { lock.withLock { count } }
}
