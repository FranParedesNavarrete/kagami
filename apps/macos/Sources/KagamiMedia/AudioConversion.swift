import AudioToolbox
import CoreMedia
import Foundation
import KagamiCore

extension PCMLayout {
	public init(_ description: AudioStreamBasicDescription) {
		self.init(
			sampleRate: description.mSampleRate,
			channels: Int(description.mChannelsPerFrame),
			isFloat: description.mFormatFlags & kAudioFormatFlagIsFloat != 0,
			isNonInterleaved: description.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0,
			bitsPerChannel: Int(description.mBitsPerChannel))
	}
}

extension PCMConverter {
	/// Convierte los datos de un `AudioBufferList` (de un `CMSampleBuffer`).
	public mutating func convert(_ list: UnsafeMutableAudioBufferListPointer) -> [Int16] {
		let planes = list.map { UnsafeRawBufferPointer(start: $0.mData, count: Int($0.mDataByteSize)) }
		let frames: Int
		if layout.isNonInterleaved {
			frames = (planes.first?.count ?? 0) / max(1, layout.bitsPerChannel / 8)
		} else {
			frames = (planes.first?.count ?? 0) / max(1, layout.channels * layout.bitsPerChannel / 8)
		}
		return convert(planes: planes, frames: frames)
	}
}
