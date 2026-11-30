import Foundation

public enum ServerEndpoint {
	/// Acepta "host", "host:7421", "https://host", "ws://host:7421/lo-que-sea"
	/// y devuelve la URL del WebSocket (siempre /ws). Sin esquema se asume https.
	public static func websocketURL(from input: String) -> URL? {
		guard var components = components(from: input) else { return nil }
		components.scheme = components.scheme == "http" || components.scheme == "ws" ? "ws" : "wss"
		components.path = "/ws"
		components.query = nil
		components.fragment = nil
		return components.url
	}

	/// URL web equivalente para "Open kagami in browser".
	public static func webURL(from input: String) -> URL? {
		guard var components = components(from: input) else { return nil }
		components.scheme = components.scheme == "http" || components.scheme == "ws" ? "http" : "https"
		components.path = "/"
		components.query = nil
		components.fragment = nil
		return components.url
	}

	private static func components(from input: String) -> URLComponents? {
		let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
		guard !trimmed.isEmpty else { return nil }
		let withScheme = trimmed.contains("://") ? trimmed : "https://\(trimmed)"
		guard let components = URLComponents(string: withScheme),
			let scheme = components.scheme?.lowercased(),
			["http", "https", "ws", "wss"].contains(scheme),
			let host = components.host, !host.isEmpty
		else { return nil }
		var result = components
		result.scheme = scheme
		return result
	}
}
