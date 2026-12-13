import Foundation
import Testing

@testable import KagamiCore

@Suite struct UpdateCheckTests {
	private func v(_ text: String) -> SemanticVersion { SemanticVersion(text)! }

	private func release(
		_ tag: String, draft: Bool = false, assets: [String]? = nil, body: String? = nil
	) -> GitHubRelease {
		let names = assets ?? ["kagami-\(tag.drop(while: { $0 == "v" })).dmg"]
		return GitHubRelease(
			tagName: tag, draft: draft, prerelease: true, body: body,
			assets: names.map { .init(name: $0, browserDownloadURL: URL(string: "https://example.com/\($0)")!) })
	}

	@Test func parsesVersions() {
		#expect(v("0.2.3") == SemanticVersion(major: 0, minor: 2, patch: 3))
		#expect(v("v1.10.0") == SemanticVersion(major: 1, minor: 10, patch: 0))
		#expect(v("1.0.0-rc.1").prerelease == ["rc", "1"])
		#expect(v("1.0.0+build5") == v("1.0.0"))
		for bad in ["", "v", "1.2", "1.2.3.4", "a.b.c", "1.2.x", "1..3", "1.2.3-", "1.2.3-a..b", "-1.2.3", "nightly", "١.٢.٣"] {
			#expect(SemanticVersion(bad) == nil, "\(bad)")
		}
	}

	@Test func ordersVersions() {
		#expect(v("0.2.10") > v("0.2.9"))
		#expect(v("0.10.0") > v("0.9.9"))
		#expect(v("1.0.0") > v("0.99.99"))
		#expect(v("1.0.0") > v("1.0.0-rc.1"))
		#expect(v("1.0.0-rc.1") > v("1.0.0-beta.11"))
		#expect(v("1.0.0-beta.11") > v("1.0.0-beta.2"))
		#expect(v("1.0.0-beta.2") > v("1.0.0-beta"))
		#expect(v("1.0.0-beta") > v("1.0.0-alpha.1"))
		#expect(v("1.0.0-1") < v("1.0.0-alpha"))
		#expect(!(v("1.0.0") < v("1.0.0")))
		#expect(v("0.2.4-rc.1") > v("0.2.3"))
	}

	@Test func extractsSHA() {
		let hex = String(repeating: "ab", count: 32)
		#expect(UpdateCheck.sha256(inNotes: "Notes\n\nSHA-256: \(hex)\n") == hex)
		#expect(UpdateCheck.sha256(inNotes: "sha-256: `\(hex.uppercased())`") == hex)
		#expect(UpdateCheck.sha256(inNotes: "SHA-256 `kagami-0.2.2.dmg`: `\(hex)`") == hex)
		#expect(UpdateCheck.sha256(inNotes: "SHA-256: abc123") == nil)
		#expect(UpdateCheck.sha256(inNotes: "SHA-256: \(hex)ff") == nil)
		#expect(UpdateCheck.sha256(inNotes: "nothing here") == nil)
		#expect(UpdateCheck.sha256(inNotes: nil) == nil)
	}

	@Test func picksHighestNewerRelease() {
		let releases = [release("v0.2.3"), release("v0.2.5"), release("v0.2.4"), release("v0.2.2")]
		let update = UpdateCheck.latestUpdate(in: releases, current: v("0.2.3"))
		#expect(update?.version == v("0.2.5"))
		#expect(update?.dmgURL.lastPathComponent == "kagami-0.2.5.dmg")
	}

	@Test func nothingWhenCurrentOrNewer() {
		let releases = [release("v0.2.3"), release("v0.2.2")]
		#expect(UpdateCheck.latestUpdate(in: releases, current: v("0.2.3")) == nil)
		#expect(UpdateCheck.latestUpdate(in: releases, current: v("0.3.0")) == nil)
		#expect(UpdateCheck.latestUpdate(in: [], current: v("0.2.3")) == nil)
	}

	@Test func skipsDraftsAndReleasesWithoutDMG() {
		let releases = [
			release("v0.3.0", draft: true),
			release("v0.2.9", assets: ["notes.txt", "kagami-0.2.9.zip"]),
			release("v0.2.8", assets: []),
			release("v0.2.4"),
		]
		#expect(UpdateCheck.latestUpdate(in: releases, current: v("0.2.3"))?.version == v("0.2.4"))
	}

	@Test func skipsNonSemverTagsAndInsecureAssets() {
		var insecure = release("v0.2.9")
		insecure = GitHubRelease(
			tagName: "v0.2.9",
			assets: [.init(name: "kagami-0.2.9.dmg", browserDownloadURL: URL(string: "http://example.com/kagami-0.2.9.dmg")!)])
		let releases = [release("nightly"), insecure, release("v0.2.4")]
		#expect(UpdateCheck.latestUpdate(in: releases, current: v("0.2.3"))?.version == v("0.2.4"))
	}

	@Test func includesPrereleaseVersions() {
		let update = UpdateCheck.latestUpdate(in: [release("v0.3.0-rc.1")], current: v("0.2.3"))
		#expect(update?.version == v("0.3.0-rc.1"))
		#expect(UpdateCheck.latestUpdate(in: [release("v0.2.3-rc.1")], current: v("0.2.3")) == nil)
	}

	@Test func carriesSHAFromNotes() {
		let hex = String(repeating: "0f", count: 32)
		let withSHA = UpdateCheck.latestUpdate(in: [release("v0.2.4", body: "SHA-256: \(hex)")], current: v("0.2.3"))
		#expect(withSHA?.sha256 == hex)
		#expect(UpdateCheck.latestUpdate(in: [release("v0.2.4")], current: v("0.2.3"))?.sha256 == nil)
	}

	@Test func decodesGitHubPayload() throws {
		let json = """
			[{"tag_name":"v0.2.3","draft":false,"prerelease":true,"body":null,
			  "assets":[{"name":"kagami-0.2.3.dmg","size":123,"browser_download_url":"https://github.com/x/y/releases/download/v0.2.3/kagami-0.2.3.dmg","extra":1}],"id":9},
			 {"tag_name":"v0.2.2"}]
			"""
		let releases = try UpdateCheck.decodeReleases(Data(json.utf8))
		#expect(releases.count == 2)
		#expect(releases[0].assets.first?.size == 123)
		#expect(releases[1].assets.isEmpty && !releases[1].draft)
		#expect(throws: Error.self) { try UpdateCheck.decodeReleases(Data("{}".utf8)) }
	}
}
