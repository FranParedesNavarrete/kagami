import Foundation

// Port de apps/web/src/lib/audioQuality.ts. libwebrtc negocia Opus mono a
// ~32 kbps (perfil de videollamada); no hay API de alto nivel para pedir
// estereo, asi que el unico mecanismo es tocar el a=fmtp del SDP a mano.
public enum SDPTools {
	static let opusParams: [(String, String)] = [
		("stereo", "1"),
		("sprop-stereo", "1"),
		("maxaveragebitrate", "128000"),
	]

	public static let audioMaxBitrate = 128_000

	public static func withStereoOpus(_ sdp: String) -> String {
		var lines = sdp.components(separatedBy: "\r\n")
		guard let payload = opusPayloadType(in: lines) else { return sdp }
		let fmtpPrefix = "a=fmtp:\(payload) "

		var sawFmtp = false
		lines = lines.map { line in
			guard line.hasPrefix(fmtpPrefix) else { return line }
			sawFmtp = true
			return mergeFmtp(line, prefix: fmtpPrefix)
		}

		if !sawFmtp, let index = lines.firstIndex(where: { $0.hasPrefix("a=rtpmap:\(payload) opus/") }) {
			let params = opusParams.map { "\($0.0)=\($0.1)" }.joined(separator: ";")
			lines.insert(fmtpPrefix + params, at: index + 1)
		}
		return lines.joined(separator: "\r\n")
	}

	private static func opusPayloadType(in lines: [String]) -> String? {
		for line in lines where line.hasPrefix("a=rtpmap:") && line.lowercased().contains(" opus/48000") {
			let rest = line.dropFirst("a=rtpmap:".count)
			return rest.split(separator: " ").first.map(String.init)
		}
		return nil
	}

	// Fusiona con los parametros que ya traiga la linea (minptime,
	// useinbandfec...) en vez de machacarla.
	private static func mergeFmtp(_ line: String, prefix: String) -> String {
		var keys: [String] = []
		var values: [String: String] = [:]
		for pair in line.dropFirst(prefix.count).split(separator: ";") {
			let parts = pair.split(separator: "=", maxSplits: 1).map {
				$0.trimmingCharacters(in: .whitespaces)
			}
			guard let key = parts.first, !key.isEmpty else { continue }
			if values[key] == nil { keys.append(key) }
			values[key] = parts.count > 1 ? parts[1] : ""
		}
		for (key, value) in opusParams {
			if values[key] == nil { keys.append(key) }
			values[key] = value
		}
		let merged = keys.map { key in
			let value = values[key] ?? ""
			return value.isEmpty ? key : "\(key)=\(value)"
		}
		return prefix + merged.joined(separator: ";")
	}
}
