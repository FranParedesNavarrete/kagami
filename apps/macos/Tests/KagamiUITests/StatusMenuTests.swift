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
		return (StatusMenuController(session: session, windows: WindowCoordinator(session: session)), session)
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

	@Test func fixedSettingsLockDuringSession() {
		let (controller, session) = makeController()
		let resolution = controller.qualityItem.submenu!.items.first { $0.title == "1080p" }!
		controller.apply()
		#expect(resolution.isEnabled)

		session.setStateForTesting(phase: .sharing(code: "AB3K"), stats: StreamStats())
		controller.apply()
		#expect(!resolution.isEnabled)
		let bitrate = controller.qualityItem.submenu!.items.first { $0.title.hasSuffix("12 Mbps") }!
		#expect(bitrate.isEnabled)
	}

	@Test func menuBarIconIsTemplate() {
		for variant: MenuBarIcon.Variant in [.idle, .connecting, .sharing, .paused] {
			let image = MenuBarIcon.image(for: variant)
			#expect(image.isTemplate)
			#expect(image.size.height == 18)
		}
	}
}
