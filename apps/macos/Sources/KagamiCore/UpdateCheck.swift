import Foundation

/// Version semver `MAJOR.MINOR.PATCH[-prerelease][+build]`, con prefijo `v` opcional.
public struct SemanticVersion: Equatable, Hashable, Comparable, Sendable, CustomStringConvertible {
	public let major: Int
	public let minor: Int
	public let patch: Int
	public let prerelease: [String]

	public init(major: Int, minor: Int, patch: Int, prerelease: [String] = []) {
		self.major = major
		self.minor = minor
		self.patch = patch
		self.prerelease = prerelease
	}

	/// Rechaza lo que no sea exactamente tres numeros (un tag como `v1.2` o
	/// `nightly` no es una version instalable).
	public init?(_ text: String) {
		var rest = Substring(text.trimmingCharacters(in: .whitespaces))
		if rest.first == "v" || rest.first == "V" { rest = rest.dropFirst() }
		// El metadato de build no cuenta para la precedencia.
		if let plus = rest.firstIndex(of: "+") { rest = rest[..<plus] }
		var pre: [String] = []
		if let dash = rest.firstIndex(of: "-") {
			let suffix = rest[rest.index(after: dash)...]
			pre = suffix.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
			guard !pre.isEmpty, pre.allSatisfy({ !$0.isEmpty && $0.allSatisfy(Self.isIdentifierCharacter) }) else { return nil }
			rest = rest[..<dash]
		}
		let numbers = rest.split(separator: ".", omittingEmptySubsequences: false)
		guard numbers.count == 3 else { return nil }
		var values: [Int] = []
		for number in numbers {
			guard !number.isEmpty, number.allSatisfy(\.isASCII), number.allSatisfy(\.isNumber), let value = Int(number) else {
				return nil
			}
			values.append(value)
		}
		self.init(major: values[0], minor: values[1], patch: values[2], prerelease: pre)
	}

	private static func isIdentifierCharacter(_ c: Character) -> Bool {
		c.isASCII && (c.isLetter || c.isNumber || c == "-")
	}

	public var description: String {
		let base = "\(major).\(minor).\(patch)"
		return prerelease.isEmpty ? base : base + "-" + prerelease.joined(separator: ".")
	}

	public static func < (a: SemanticVersion, b: SemanticVersion) -> Bool {
		if (a.major, a.minor, a.patch) != (b.major, b.minor, b.patch) {
			return (a.major, a.minor, a.patch) < (b.major, b.minor, b.patch)
		}
		// Con el mismo numero, una version sin sufijo es posterior a cualquiera con sufijo.
		if a.prerelease.isEmpty || b.prerelease.isEmpty { return !a.prerelease.isEmpty && b.prerelease.isEmpty }
		for (x, y) in zip(a.prerelease, b.prerelease) where x != y {
			switch (Int(x), Int(y)) {
			case (let m?, let n?): return m < n
			// Los identificadores numericos preceden a los alfanumericos.
			case (.some, nil): return true
			case (nil, .some): return false
			default: return x < y
			}
		}
		return a.prerelease.count < b.prerelease.count
	}
}

/// Un release tal como lo devuelve `GET /repos/:owner/:repo/releases`.
public struct GitHubRelease: Decodable, Equatable, Sendable {
	public struct Asset: Decodable, Equatable, Sendable {
		public let name: String
		public let browserDownloadURL: URL
		public let size: Int?

		enum CodingKeys: String, CodingKey {
			case name, size
			case browserDownloadURL = "browser_download_url"
		}

		public init(name: String, browserDownloadURL: URL, size: Int? = nil) {
			self.name = name
			self.browserDownloadURL = browserDownloadURL
			self.size = size
		}
	}

	public let tagName: String
	public let draft: Bool
	public let prerelease: Bool
	public let body: String?
	public let assets: [Asset]

	enum CodingKeys: String, CodingKey {
		case draft, prerelease, body, assets
		case tagName = "tag_name"
	}

	public init(tagName: String, draft: Bool = false, prerelease: Bool = false, body: String? = nil, assets: [Asset] = []) {
		self.tagName = tagName
		self.draft = draft
		self.prerelease = prerelease
		self.body = body
		self.assets = assets
	}

	public init(from decoder: Decoder) throws {
		let c = try decoder.container(keyedBy: CodingKeys.self)
		tagName = try c.decode(String.self, forKey: .tagName)
		draft = try c.decodeIfPresent(Bool.self, forKey: .draft) ?? false
		prerelease = try c.decodeIfPresent(Bool.self, forKey: .prerelease) ?? false
		body = try c.decodeIfPresent(String.self, forKey: .body)
		assets = try c.decodeIfPresent([Asset].self, forKey: .assets) ?? []
	}
}

/// Actualizacion elegida: lo necesario para descargarla y verificarla.
public struct AvailableUpdate: Equatable, Sendable {
	public let version: SemanticVersion
	public let dmgURL: URL
	/// `nil` en releases antiguos sin linea `SHA-256:` en las notas.
	public let sha256: String?

	public init(version: SemanticVersion, dmgURL: URL, sha256: String?) {
		self.version = version
		self.dmgURL = dmgURL
		self.sha256 = sha256
	}
}

public enum UpdateCheck {
	public static let releasesURL = URL(string: "https://api.github.com/repos/FranParedesNavarrete/kagami/releases?per_page=10")!

	public static func userAgent(version: SemanticVersion) -> String { "kagami-mac/\(version)" }

	public static func decodeReleases(_ data: Data) throws -> [GitHubRelease] {
		try JSONDecoder().decode([GitHubRelease].self, from: data)
	}

	/// Linea `SHA-256: <hex>` de las notas del release, en minusculas. Los releases
	/// antiguos usan `SHA-256 `kagami-X.dmg`: `<hex>``: el nombre entre comillas se salta
	/// porque sus letras tambien son hexadecimales.
	public static func sha256(inNotes notes: String?) -> String? {
		guard let notes,
			let match = notes.firstMatch(of: /(?i)sha-?256(?:\s*`[^`\n]*`)?[^0-9a-fA-F\n]*([0-9a-fA-F]{64})(?![0-9a-fA-F])/)
		else { return nil }
		return String(match.1).lowercased()
	}

	/// El release mas alto por semver, posterior a `current`, que no sea borrador
	/// y lleve un `kagami-*.dmg` descargable por https. Los pre-releases cuentan.
	public static func latestUpdate(in releases: [GitHubRelease], current: SemanticVersion) -> AvailableUpdate? {
		var best: AvailableUpdate?
		for release in releases where !release.draft {
			guard let version = SemanticVersion(release.tagName), version > current else { continue }
			if let best, best.version >= version { continue }
			// Con varios DMG gana el que lleva la version exacta en el nombre.
			let candidates = release.assets.filter {
				$0.name.hasPrefix("kagami-") && $0.name.hasSuffix(".dmg") && $0.browserDownloadURL.scheme == "https"
			}
			guard let asset = candidates.first(where: { $0.name == "kagami-\(version).dmg" }) ?? candidates.first else { continue }
			best = AvailableUpdate(version: version, dmgURL: asset.browserDownloadURL, sha256: sha256(inNotes: release.body))
		}
		return best
	}
}
