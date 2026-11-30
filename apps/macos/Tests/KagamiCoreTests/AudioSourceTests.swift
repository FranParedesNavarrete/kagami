import Foundation
import Testing

@testable import KagamiCore

@Suite struct AudioSourceTests {
	@Test func defaultsToSystemAudioAndAutoAspect() {
		let settings = QualitySettings()
		#expect(settings.audioSource == .system)
		#expect(settings.aspect == .auto)
	}

	@Test func everyChoiceSurvivesAJSONRoundTrip() throws {
		for source: AudioSourceChoice in [.system, .none, .device(uid: "BlackHole2ch_UID", name: "BlackHole 2ch")] {
			var settings = QualitySettings()
			settings.audioSource = source
			settings.aspect = .ratio21x9
			let data = try JSONEncoder().encode(settings)
			let decoded = try JSONDecoder().decode(QualitySettings.self, from: data)
			#expect(decoded == settings)
		}
	}

	@Test func persistsThroughUserDefaults() throws {
		let defaults = try #require(UserDefaults(suiteName: "kagami-audio-source-\(UUID().uuidString)"))
		var settings = QualitySettings()
		settings.audioSource = .device(uid: "uid-1", name: "BlackHole 2ch")
		defaults.set(try JSONEncoder().encode(settings), forKey: "qualitySettings")
		let stored = try JSONDecoder().decode(QualitySettings.self, from: try #require(defaults.data(forKey: "qualitySettings")))
		#expect(stored.audioSource.deviceUID == "uid-1")
	}

	@Test func settingsSavedByVersion02xAreMigrated() throws {
		let withAudio = #"{"mode":"movie","resolution":"p720","bitrate":"mbps8","codec":"vp8","includeSystemAudio":true}"#
		let muted = #"{"mode":"desktop","resolution":"p1080","bitrate":"automatic","codec":"h264","includeSystemAudio":false}"#
		let migratedOn = try JSONDecoder().decode(QualitySettings.self, from: Data(withAudio.utf8))
		#expect(migratedOn.audioSource == .system)
		#expect(migratedOn.mode == .movie && migratedOn.resolution == .p720 && migratedOn.codec == .vp8)
		let migratedOff = try JSONDecoder().decode(QualitySettings.self, from: Data(muted.utf8))
		#expect(migratedOff.audioSource == .none)
		#expect(migratedOff.aspect == .auto)
	}

	@Test func unknownKindFallsBackToSystem() throws {
		let json = #"{"audioSource":{"kind":"quantum"}}"#
		#expect(try JSONDecoder().decode(QualitySettings.self, from: Data(json.utf8)).audioSource == .system)
	}
}
