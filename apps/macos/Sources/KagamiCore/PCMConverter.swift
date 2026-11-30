import Foundation

/// Descripcion del PCM de entrada (lo que dice el `AudioStreamBasicDescription`
/// real del buffer, no lo que se pidio en la configuracion).
public struct PCMLayout: Equatable, Sendable {
	public var sampleRate: Double
	public var channels: Int
	public var isFloat: Bool
	public var isNonInterleaved: Bool
	public var bitsPerChannel: Int

	public init(sampleRate: Double, channels: Int, isFloat: Bool, isNonInterleaved: Bool, bitsPerChannel: Int) {
		self.sampleRate = sampleRate
		self.channels = channels
		self.isFloat = isFloat
		self.isNonInterleaved = isNonInterleaved
		self.bitsPerChannel = bitsPerChannel
	}
}

/// Convierte PCM de cualquier disposicion habitual (Float32/Int16/Int32,
/// intercalado o por planos, mono o multicanal, cualquier frecuencia) a Int16
/// estereo intercalado a 48 kHz, que es lo que consume libwebrtc.
public struct PCMConverter: Sendable {
	public static let outputRate = 48_000.0

	public let layout: PCMLayout
	// Remuestreo lineal en streaming: la muestra anterior y la fase fraccionaria
	// pasan de un bloque al siguiente para que no haya saltos en las uniones.
	private var previous: (left: Float, right: Float) = (0, 0)
	private var phase = 0.0

	public init(layout: PCMLayout) { self.layout = layout }

	public var needsResampling: Bool { abs(layout.sampleRate - Self.outputRate) > 0.5 }

	/// `planes` es un buffer por entrada del `AudioBufferList` (uno solo si va
	/// intercalado, uno por canal si no). Devuelve L,R,L,R... Int16 a 48 kHz.
	public mutating func convert(planes: [UnsafeRawBufferPointer], frames: Int) -> [Int16] {
		guard frames > 0, layout.channels > 0, !planes.isEmpty else { return [] }
		var left = [Float](repeating: 0, count: frames)
		var right = [Float](repeating: 0, count: frames)
		for frame in 0..<frames {
			left[frame] = sample(planes: planes, channel: 0, frame: frame)
			right[frame] = layout.channels > 1 ? sample(planes: planes, channel: 1, frame: frame) : left[frame]
		}
		return needsResampling ? resample(left: left, right: right) : pack(left: left, right: right)
	}

	private func sample(planes: [UnsafeRawBufferPointer], channel: Int, frame: Int) -> Float {
		let plane = layout.isNonInterleaved ? min(channel, planes.count - 1) : 0
		let stride = layout.isNonInterleaved ? 1 : layout.channels
		let index = frame * stride + (layout.isNonInterleaved ? 0 : channel)
		let buffer = planes[plane]
		switch (layout.isFloat, layout.bitsPerChannel) {
		case (true, 32):
			guard (index + 1) * 4 <= buffer.count else { return 0 }
			return buffer.loadUnaligned(fromByteOffset: index * 4, as: Float.self)
		case (false, 16):
			guard (index + 1) * 2 <= buffer.count else { return 0 }
			return Float(buffer.loadUnaligned(fromByteOffset: index * 2, as: Int16.self)) / 32768
		case (false, 32):
			guard (index + 1) * 4 <= buffer.count else { return 0 }
			return Float(buffer.loadUnaligned(fromByteOffset: index * 4, as: Int32.self)) / 2_147_483_648
		default:
			return 0
		}
	}

	private static func int16(_ value: Float) -> Int16 {
		guard value.isFinite else { return 0 }
		return Int16((max(-1, min(1, value)) * 32767).rounded())
	}

	private func pack(left: [Float], right: [Float]) -> [Int16] {
		var out = [Int16](repeating: 0, count: left.count * 2)
		for frame in 0..<left.count {
			out[frame * 2] = Self.int16(left[frame])
			out[frame * 2 + 1] = Self.int16(right[frame])
		}
		return out
	}

	private mutating func resample(left: [Float], right: [Float]) -> [Int16] {
		let count = left.count
		let step = layout.sampleRate / Self.outputRate
		var out: [Int16] = []
		out.reserveCapacity(Int(Double(count) / step) * 2 + 4)
		var position = phase
		func value(_ samples: [Float], _ previous: Float, _ index: Int) -> Float {
			index < 0 ? previous : samples[index]
		}
		while position < Double(count - 1) {
			let index = Int(position.rounded(.down))
			let t = Float(position - Double(index))
			let l0 = value(left, previous.left, index), l1 = value(left, previous.left, index + 1)
			let r0 = value(right, previous.right, index), r1 = value(right, previous.right, index + 1)
			out.append(Self.int16(l0 + (l1 - l0) * t))
			out.append(Self.int16(r0 + (r1 - r0) * t))
			position += step
		}
		phase = position - Double(count)
		previous = (left[count - 1], right[count - 1])
		return out
	}
}
