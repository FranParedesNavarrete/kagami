import Foundation
import Security
import Testing

@testable import KagamiUI

@Suite struct UpdateVerifierTests {
	private func makeApp(identifier: String = "test.kagami", version: String = "1.2.3", in dir: URL) throws -> URL {
		let app = dir.appendingPathComponent("kagami.app")
		let macOS = app.appendingPathComponent("Contents/MacOS")
		try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
		try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: macOS.appendingPathComponent("KagamiMac"))
		let info: [String: Any] = [
			"CFBundleIdentifier": identifier, "CFBundleShortVersionString": version, "CFBundleExecutable": "KagamiMac",
			"CFBundlePackageType": "APPL",
		]
		try (info as NSDictionary).write(to: app.appendingPathComponent("Contents/Info.plist"))
		let codesign = Process()
		codesign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
		codesign.arguments = ["--force", "-s", "-", "--identifier", identifier, app.path]
		codesign.standardError = FileHandle.nullDevice
		try codesign.run()
		codesign.waitUntilExit()
		try #require(codesign.terminationStatus == 0)
		return app
	}

	private func requirement(_ text: String) throws -> SecRequirement {
		var requirement: SecRequirement?
		try #require(SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess)
		return try #require(requirement)
	}

	private func scratch() throws -> URL {
		let dir = FileManager.default.temporaryDirectory.appendingPathComponent("kagami-verifier-\(UUID().uuidString)")
		try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
		return dir
	}

	@Test func acceptsMatchingSignatureIdentifierAndVersion() throws {
		let dir = try scratch()
		defer { try? FileManager.default.removeItem(at: dir) }
		let app = try makeApp(in: dir)
		try UpdateVerifier.verify(
			app: app, requirement: requirement(#"identifier "test.kagami""#), bundleIdentifier: "test.kagami", version: "1.2.3")
	}

	@Test func rejectsBundleNotSignedByTheRunningCertificate() throws {
		let dir = try scratch()
		defer { try? FileManager.default.removeItem(at: dir) }
		let app = try makeApp(identifier: "es.kagami.mac", in: dir)
		let pinned = try requirement(
			#"identifier "es.kagami.mac" and certificate leaf = H"0000000000000000000000000000000000000000""#)
		#expect(throws: UpdateVerificationError.self) {
			try UpdateVerifier.verify(app: app, requirement: pinned, bundleIdentifier: "es.kagami.mac", version: "1.2.3")
		}
	}

	@Test func rejectsTamperedBundle() throws {
		let dir = try scratch()
		defer { try? FileManager.default.removeItem(at: dir) }
		let app = try makeApp(in: dir)
		let binary = app.appendingPathComponent("Contents/MacOS/KagamiMac")
		var data = try Data(contentsOf: binary)
		data.append(contentsOf: [0, 1, 2, 3])
		try data.write(to: binary)
		#expect(throws: UpdateVerificationError.self) {
			try UpdateVerifier.verify(
				app: app, requirement: requirement(#"identifier "test.kagami""#), bundleIdentifier: "test.kagami", version: "1.2.3")
		}
	}

	@Test func rejectsWrongIdentifierAndVersion() throws {
		let dir = try scratch()
		defer { try? FileManager.default.removeItem(at: dir) }
		let app = try makeApp(in: dir)
		let any = try requirement(#"identifier "test.kagami""#)
		#expect(throws: UpdateVerificationError.identifierMismatch("test.kagami")) {
			try UpdateVerifier.verify(app: app, requirement: any, bundleIdentifier: "es.kagami.mac", version: "1.2.3")
		}
		#expect(throws: UpdateVerificationError.versionMismatch("1.2.3")) {
			try UpdateVerifier.verify(app: app, requirement: any, bundleIdentifier: "test.kagami", version: "1.2.4")
		}
	}

	@Test func missingBundleIsUnreadableOrInvalid() throws {
		#expect(throws: UpdateVerificationError.self) {
			try UpdateVerifier.verify(
				app: URL(fileURLWithPath: "/nonexistent/kagami.app"), requirement: requirement(#"anchor apple"#),
				bundleIdentifier: "x", version: "1")
		}
	}

	@Test func sha256MatchesKnownDigest() throws {
		let dir = try scratch()
		defer { try? FileManager.default.removeItem(at: dir) }
		let file = dir.appendingPathComponent("a.bin")
		try Data("abc".utf8).write(to: file)
		#expect(try UpdateInstaller.sha256(of: file) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
	}
}
