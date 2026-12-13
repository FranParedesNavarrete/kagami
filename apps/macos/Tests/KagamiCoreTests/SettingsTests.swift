import Foundation
import Testing

@testable import KagamiCore

@Suite struct SettingsTests {
	@Test func serverURLs() {
		#expect(ServerEndpoint.websocketURL(from: "https://kagami.lan")?.absoluteString == "wss://kagami.lan/ws")
		#expect(ServerEndpoint.websocketURL(from: "kagami.lan")?.absoluteString == "wss://kagami.lan/ws")
		#expect(ServerEndpoint.websocketURL(from: "http://10.0.0.2:7421/x?y=1")?.absoluteString == "ws://10.0.0.2:7421/ws")
		#expect(ServerEndpoint.websocketURL(from: "ws://h:1")?.absoluteString == "ws://h:1/ws")
		#expect(ServerEndpoint.websocketURL(from: "") == nil)
		#expect(ServerEndpoint.websocketURL(from: "ftp://h") == nil)
		#expect(ServerEndpoint.webURL(from: "http://10.0.0.2:7421/ws")?.absoluteString == "http://10.0.0.2:7421/")
		#expect(ServerEndpoint.webURL(from: "kagami.lan")?.absoluteString == "https://kagami.lan/")
	}

	@Test func qualityDefaults() {
		let settings = QualitySettings()
		#expect(settings.resolution == .p1080)
		#expect(settings.codec == .h264)
		#expect(settings.maxBitrate == 5_000_000)
		var movie = settings
		movie.mode = .movie
		#expect(movie.maxBitrate == 8_000_000)
		#expect(CaptureMode.movie.framesPerSecond == 30)
		movie.bitrate = .mbps12
		#expect(movie.maxBitrate == 12_000_000)
	}

	@Test func canvasSizes() {
		#expect(ResolutionPreset.p720.canvasSize(nativeWidth: 3024, nativeHeight: 1964) == (1280, 720))
		#expect(ResolutionPreset.p1080.canvasSize(nativeWidth: 3024, nativeHeight: 1964) == (1920, 1080))
		let capped = ResolutionPreset.nativeCapped.canvasSize(nativeWidth: 5120, nativeHeight: 2880)
		#expect(capped == (2560, 1440))
		let small = ResolutionPreset.nativeCapped.canvasSize(nativeWidth: 1366, nativeHeight: 768)
		#expect(small.width == 1366 && small.height % 2 == 0)
	}

	@Test func stereoOpusMergesExistingFmtp() {
		let sdp = [
			"v=0", "m=audio 9 UDP/TLS/RTP/SAVPF 111", "a=rtpmap:111 opus/48000/2",
			"a=fmtp:111 minptime=10;useinbandfec=1", "",
		].joined(separator: "\r\n")
		let out = SDPTools.withStereoOpus(sdp)
		#expect(
			out.contains("a=fmtp:111 minptime=10;useinbandfec=1;stereo=1;sprop-stereo=1;maxaveragebitrate=128000"))
	}

	@Test func stereoOpusInsertsFmtpWhenMissing() {
		let sdp = ["m=audio 9 RTP/AVP 109", "a=rtpmap:109 opus/48000/2", ""].joined(separator: "\r\n")
		let out = SDPTools.withStereoOpus(sdp)
		#expect(out.contains("a=rtpmap:109 opus/48000/2\r\na=fmtp:109 stereo=1;sprop-stereo=1;maxaveragebitrate=128000"))
	}

	@Test func stereoOpusLeavesSdpWithoutOpus() {
		let sdp = "m=video 9 RTP/AVP 96\r\na=rtpmap:96 VP8/90000\r\n"
		#expect(SDPTools.withStereoOpus(sdp) == sdp)
	}

	@Test func newFieldsDefaultWhenMissingFromOldSettings() throws {
		let old = #"{"mode":"movie","resolution":"p720","bitrate":"mbps8","codec":"vp8","audioSource":{"kind":"system"},"aspect":"expanded"}"#
		let settings = try JSONDecoder().decode(QualitySettings.self, from: Data(old.utf8))
		#expect(settings.showsCursor)
		#expect(!settings.muteLocalAudio)
		#expect(settings.mode == .movie && settings.aspect == .expanded && settings.codec == .vp8)
		let empty = try JSONDecoder().decode(QualitySettings.self, from: Data("{}".utf8))
		#expect(empty.showsCursor && !empty.muteLocalAudio)
	}

	@Test func cursorAndMuteSurviveARoundTrip() throws {
		var settings = QualitySettings()
		settings.showsCursor = false
		settings.muteLocalAudio = true
		let decoded = try JSONDecoder().decode(QualitySettings.self, from: JSONEncoder().encode(settings))
		#expect(decoded == settings)
		#expect(!decoded.showsCursor && decoded.muteLocalAudio)
	}

	@Test func cursorIsIndependentOfCaptureMode() {
		for mode in CaptureMode.allCases {
			var settings = QualitySettings()
			settings.mode = mode
			#expect(settings.showsCursor)
		}
	}
}
