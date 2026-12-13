import AppKit
import Foundation
import Testing

import KagamiCore
@testable import KagamiMedia
@testable import KagamiUI

@MainActor
@Suite struct StatusMenuTests {
	private func makeController() -> (StatusMenuController, SenderSession) {
		let defaults = UserDefaults(suiteName: "kagami-ui-tests-\(UUID().uuidString)")!
		let session = SenderSession(defaults: defaults)
		let updater = AppUpdater(session: session)
		return (StatusMenuController(session: session, windows: WindowCoordinator(session: session, updater: updater), updater: updater), session)
	}

	private func identities(_ menu: NSMenu) -> [ObjectIdentifier] {
		menu.items.flatMap { item in
			[ObjectIdentifier(item)] + (item.submenu.map(identities) ?? [])
		}
	}

	@Test func statsTicksNeverRebuildMenuItems() async throws {
		let (controller, session) = makeController()
		session.setStateForTesting(phase: .sharing(code: "AB3K"), stats: StreamStats())
		controller.apply()
		let before = identities(controller.menu)
		let qualityMenu = try #require(controller.qualityItem.submenu)

		for tick in 1...5 {
			var stats = StreamStats()
			stats.width = 1920
			stats.height = 1080
			stats.fps = 30
			stats.kbps = 4000 + tick
			session.setStateForTesting(phase: .sharing(code: "AB3K"), stats: stats)
			try await Task.sleep(for: .milliseconds(30))
		}

		#expect(identities(controller.menu) == before)
		#expect(controller.qualityItem.submenu === qualityMenu)
		#expect(controller.menu.items.contains { $0.title.contains("4005") })
	}

	@Test func resolutionAndCodecAreOnlyEditableWhenSharingOrIdle() {
		let (controller, session) = makeController()
		let resolution = controller.qualityItem.submenu!.items.first { $0.title == "1080p" }!
		let codec = controller.qualityItem.submenu!.items.first { $0.title == "VP8 (software)" }!
		controller.apply()
		#expect(resolution.isEnabled && codec.isEnabled)

		// Compartiendo se pueden cambiar: renegocia con una PeerConnection nueva.
		session.setStateForTesting(phase: .sharing(code: "AB3K"), stats: StreamStats())
		controller.apply()
		#expect(resolution.isEnabled && codec.isEnabled)

		for phase: SessionPhase in [
			.connecting(code: "AB3K"), .negotiating(code: "AB3K"), .applying(code: "AB3K"), .paused(code: "AB3K"),
			.reconnecting(code: "AB3K", paused: false),
		] {
			session.setStateForTesting(phase: phase, stats: StreamStats())
			controller.apply()
			#expect(!resolution.isEnabled && !codec.isEnabled, "\(phase)")
		}
		let bitrate = controller.qualityItem.submenu!.items.first { $0.title.hasSuffix("12 Mbps") }!
		#expect(bitrate.isEnabled)
	}

	@Test func applyingShowsItsOwnStatusLine() {
		let (controller, session) = makeController()
		session.setStateForTesting(phase: .applying(code: "AB3K"), stats: StreamStats())
		controller.apply()
		#expect(controller.menu.items.contains { $0.title.contains("Applying") && $0.title.contains("AB3K") })
	}

	@Test func aspectSubmenuHasTheFiveModesInOrderAndMarksTheCurrentOne() throws {
		let (controller, session) = makeController()
		let submenu = try #require(controller.aspectItem.submenu)
		#expect(submenu.items.map(\.title) == ["Auto", "Expanded", "16:9", "4:3", "21:9"])
		controller.apply()
		#expect(submenu.items.map(\.state) == [.on, .off, .off, .off, .off])

		let before = identities(controller.menu)
		session.settings.aspect = .ratio4x3
		controller.apply()
		#expect(submenu.items.map(\.state) == [.off, .off, .off, .on, .off])
		// Cambiar el aspecto no reconstruye nada del menu.
		#expect(identities(controller.menu) == before)
		// Y es en vivo: tambien con la sesion compartiendo.
		session.setStateForTesting(phase: .sharing(code: "AB3K"), stats: StreamStats())
		#expect(submenu.items.allSatisfy { $0.isEnabled })
	}

	@Test func audioSubmenuOffersSystemNoneAndDevicesAndMarksTheChoice() throws {
		let (controller, session) = makeController()
		let submenu = try #require(controller.audioItem.submenu)
		let titles = submenu.items.map(\.title)
		#expect(titles.contains("System audio (built-in)"))
		#expect(titles.contains("No audio"))
		controller.apply()
		let system = try #require(submenu.items.first { $0.title == "System audio (built-in)" })
		let none = try #require(submenu.items.first { $0.title == "No audio" })
		#expect(system.state == .on && none.state == .off)

		session.settings.audioSource = .none
		controller.apply()
		#expect(system.state == .off && none.state == .on)
	}

	@Test func aChosenButDisconnectedDeviceStaysListedAndSelected() throws {
		let (controller, session) = makeController()
		let submenu = try #require(controller.audioItem.submenu)
		session.settings.audioSource = .device(uid: "ghost-uid", name: "Ghost Interface 9000")
		controller.apply()
		let ghost = try #require(submenu.items.first { $0.title.contains("Ghost Interface 9000") })
		#expect(ghost.title.contains("not connected"))
		#expect(ghost.state == .on)
	}

	@Test func audioSourceChoiceSurvivesARestart() throws {
		let suite = "kagami-ui-tests-\(UUID().uuidString)"
		let defaults = try #require(UserDefaults(suiteName: suite))
		let first = SenderSession(defaults: defaults)
		first.settings.audioSource = .device(uid: "uid-9", name: "BlackHole 2ch")
		first.settings.aspect = .expanded
		let second = SenderSession(defaults: defaults)
		#expect(second.settings.audioSource == .device(uid: "uid-9", name: "BlackHole 2ch"))
		#expect(second.settings.aspect == .expanded)
	}

	@Test func menuBarIconIsTemplate() {
		for variant: MenuBarIcon.Variant in [.idle, .connecting, .sharing, .paused] {
			let image = MenuBarIcon.image(for: variant)
			#expect(image.isTemplate)
			#expect(image.size.height == 18)
		}
	}

	@Test func cursorAndMuteItemsReflectAndChangeSettings() throws {
		let (controller, session) = makeController()
		let share = try #require(controller.shareItem.submenu)
		let audio = try #require(controller.audioItem.submenu)
		let cursor = try #require(share.items.first { $0.title == "Show cursor" } as? ActionMenuItem)
		let mute = try #require(audio.items.first { $0.title == "Mute audio on this Mac" } as? ActionMenuItem)
		let before = identities(controller.menu)

		controller.apply()
		#expect(cursor.state == .on)
		#expect(mute.state == .off)

		_ = cursor.target?.perform(cursor.action)
		#expect(!session.settings.showsCursor)
		controller.apply()
		#expect(cursor.state == .off)

		_ = mute.target?.perform(mute.action)
		#expect(session.settings.muteLocalAudio)
		controller.apply()
		#expect(mute.state == .on)

		// Solo tiene sentido con audio del sistema.
		session.settings.audioSource = .none
		controller.apply()
		#expect(!mute.isEnabled)
		#expect(identities(controller.menu) == before)
	}

	@Test func cursorSettingReachesTheStreamConfigurationInEveryMode() async {
		for mode in CaptureMode.allCases {
			let capture = ScreenCapture(
				sink: MediaSink(), canvasWidth: 1920, canvasHeight: 1080, mode: mode, aspect: .auto, showsCursor: false
			) { _ in }
			#expect(!capture.makeConfiguration().showsCursor)
			await capture.setShowsCursor(true)
			#expect(capture.makeConfiguration().showsCursor)
			await capture.setMode(mode == .movie ? .desktop : .movie)
			#expect(capture.makeConfiguration().showsCursor)
		}
	}
}
