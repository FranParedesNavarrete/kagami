import Foundation

public enum SignalingEvent: Sendable {
	case connected
	case message(ServerMessage)
	/// Mensaje que no valida contra el esquema: se registra, no se procesa.
	case invalidMessage(String)
	/// Corte anormal con sala abierta: se intenta reanudar con el token.
	case reconnecting
	/// El server confirmo `room-resumed`.
	case resumed
	/// No se pudo reanudar (token invalido, sala caducada o ventana agotada).
	case resumeFailed
	case closed(String?)
}

public struct BackoffPolicy: Sendable, Equatable {
	public var baseDelay: Double
	public var maxDelay: Double
	public var maxAttempts: Int

	public init(baseDelay: Double = 0.5, maxDelay: Double = 8, maxAttempts: Int = 5) {
		self.baseDelay = baseDelay
		self.maxDelay = maxDelay
		self.maxAttempts = maxAttempts
	}

	/// Espera antes del intento `attempt` (0 = primer intento, sin espera).
	public func delay(beforeAttempt attempt: Int) -> Double {
		guard attempt > 0 else { return 0 }
		return min(maxDelay, baseDelay * pow(2, Double(min(attempt - 1, 30))))
	}

	/// ±25 % de jitter (como el cliente web) para que un Mac y una tele que
	/// perdieron el Wi-Fi a la vez no reintenten sincronizados.
	public func jitteredDelay(beforeAttempt attempt: Int, random: Double = .random(in: 0..<1)) -> Double {
		delay(beforeAttempt: attempt) * (0.75 + random * 0.5)
	}
}

/// Tiempos del latido y de la reanudacion (SPECS §6.1); inyectables para tests.
public struct SignalingTiming: Sendable, Equatable {
	public var pingInterval: Duration = .seconds(10)
	/// Sin recibir NADA durante este tiempo el socket se da por muerto.
	public var deadAfter: Duration = .seconds(25)
	/// Ventana de gracia del server (60 s) mas margen: pasada, la sala ya no existe.
	public var giveUpResumeAfter: Duration = .seconds(75)
	public var resumeBackoff = BackoffPolicy(baseDelay: 0.5, maxDelay: 5, maxAttempts: .max)

	public init() {}
}

// El server asocia el rol de emisor al socket. Un cierre LIMPIO (1000, 1001,
// 1005) o un `leave` mata la sala al instante; un corte anormal da 60 s de
// gracia en los que solo `resume-room` con el token recupera el hueco
// (SPECS §6.1). Por eso:
//  - ante un corte (error, o 25 s sin recibir nada) se cierra con 1011.
//    Medido: `task.cancel()` a secas envia un cierre sin codigo (1005) y
//    `.goingAway` un 1001, y el server toma ambos por salida deliberada y
//    mata la sala; 1006 no se puede enviar (el servidor lo rechaza como
//    trama invalida). 1011 es valido y NO esta entre los codigos limpios;
//  - con token se reconecta con backoff y se manda `resume-room`;
//  - solo `close()` (Stop/Quit) cierra con 1000, y antes va un `leave`.
public actor SignalingClient {
	public nonisolated let events: AsyncStream<SignalingEvent>
	private let continuation: AsyncStream<SignalingEvent>.Continuation
	private let url: URL
	private let backoff: BackoffPolicy
	private let timing: SignalingTiming
	private let session: URLSession
	private var task: URLSessionWebSocketTask?
	private var receiveTask: Task<Void, Never>?
	private var pingTask: Task<Void, Never>?
	private var reconnectTask: Task<Void, Never>?
	private var isClosed = false
	private var lastReceived = ContinuousClock.now
	private var pendingJoinCode: String?
	private var resumeSession: (code: String, token: String)?
	private var isResuming = false

	public init(
		url: URL,
		backoff: BackoffPolicy = BackoffPolicy(),
		timing: SignalingTiming = SignalingTiming()
	) {
		self.url = url
		self.backoff = backoff
		self.timing = timing
		// El certificado lo valida el sistema (CA interna en el llavero).
		self.session = URLSession(configuration: .default)
		(events, continuation) = AsyncStream.makeStream(of: SignalingEvent.self, bufferingPolicy: .unbounded)
	}

	/// Hay token: un corte se reanuda en vez de terminar.
	public var canResume: Bool { resumeSession != nil }

	/// Abre el socket con reintentos y backoff exponencial. Lanza si se agotan.
	public func connect() async throws {
		var lastError: Error = URLError(.cannotConnectToHost)
		for attempt in 0..<backoff.maxAttempts {
			if isClosed { throw CancellationError() }
			let wait = backoff.delay(beforeAttempt: attempt)
			if wait > 0 { try await Task.sleep(for: .seconds(wait)) }
			do {
				let socket = try await openSocket()
				task = socket
				continuation.yield(.connected)
				startLoops(for: socket)
				return
			} catch {
				lastError = error
			}
		}
		throw lastError
	}

	/// Con la reanudacion en curso solo sale `leave`: el resto se descarta (tras
	/// reanudar, cada lado renegocia lo que haga falta en vez de repetir ofertas viejas).
	public func send(_ message: ClientMessage) async throws {
		guard let task, !isClosed else { throw URLError(.notConnectedToInternet) }
		if isResuming, message != .leave { throw URLError(.notConnectedToInternet) }
		switch message {
		case .joinRoom(let code): pendingJoinCode = code
		case .leave, .createRoom: resumeSession = nil
		default: break
		}
		try await task.send(.string(try ProtocolCodec.encode(message)))
	}

	/// Cierre limpio (1000). Para salir de verdad, mandar antes `.leave`.
	public func close() {
		guard !isClosed else { return }
		isClosed = true
		receiveTask?.cancel()
		pingTask?.cancel()
		reconnectTask?.cancel()
		task?.cancel(with: .normalClosure, reason: nil)
		task = nil
		continuation.finish()
		session.invalidateAndCancel()
	}

	/// Solo para pruebas: provoca el mismo corte anormal que una caida de red.
	public func simulateAbnormalDrop() {
		socketLost("simulated")
	}

	// MARK: Conexion

	private func openSocket() async throws -> URLSessionWebSocketTask {
		var request = URLRequest(url: url)
		request.timeoutInterval = 10
		let socket = session.webSocketTask(with: request)
		socket.resume()
		do {
			// El ping solo vuelve cuando el handshake WS esta hecho.
			try await Self.ping(socket)
		} catch {
			socket.cancel(with: .internalServerError, reason: nil)
			throw error
		}
		return socket
	}

	private func startLoops(for socket: URLSessionWebSocketTask) {
		lastReceived = .now
		receiveTask = Task { [weak self] in
			while !Task.isCancelled {
				do {
					let raw = try await socket.receive()
					let text: String?
					switch raw {
					case .string(let value): text = value
					case .data(let data): text = String(data: data, encoding: .utf8)
					@unknown default: text = nil
					}
					guard let text else { continue }
					await self?.handle(text, from: socket)
				} catch {
					await self?.socketDied(socket, error)
					return
				}
			}
		}
		// Latido de aplicacion: un socket a medio morir (TCP abierto, nadie al
		// otro lado) no avisa; el web lo detecta en ~25 s y aqui igual.
		pingTask = Task { [weak self, timing] in
			while !Task.isCancelled {
				try? await Task.sleep(for: timing.pingInterval)
				if Task.isCancelled { return }
				await self?.heartbeat(socket)
			}
		}
	}

	private func heartbeat(_ socket: URLSessionWebSocketTask) async {
		guard !isClosed, task === socket else { return }
		if ContinuousClock.now - lastReceived > timing.deadAfter {
			socketLost("no data for \(timing.deadAfter)")
			return
		}
		if let text = try? ProtocolCodec.encode(.ping) { try? await socket.send(.string(text)) }
	}

	private func handle(_ text: String, from socket: URLSessionWebSocketTask) {
		guard task === socket else { return }
		lastReceived = .now
		let message: ServerMessage
		do { message = try ProtocolCodec.decode(text) } catch {
			continuation.yield(.invalidMessage(text))
			return
		}
		switch message {
		case .pong: return
		case .roomJoined(let token):
			if let code = pendingJoinCode, let token { resumeSession = (code, token) }
			pendingJoinCode = nil
		case .roomResumed:
			isResuming = false
			continuation.yield(.resumed)
		case .error where isResuming:
			// Token invalido o sala ya inexistente: fin de la sesion anterior.
			isResuming = false
			resumeSession = nil
			continuation.yield(.message(message))
			continuation.yield(.resumeFailed)
			close()
			return
		default: break
		}
		continuation.yield(.message(message))
	}

	private func socketDied(_ socket: URLSessionWebSocketTask, _ error: Error) {
		guard task === socket else { return }
		socketLost(error.localizedDescription)
	}

	private func socketLost(_ reason: String) {
		guard !isClosed, reconnectTask == nil else { return }
		receiveTask?.cancel()
		pingTask?.cancel()
		// 1011 (ver arriba): cuenta como corte, con ventana de gracia.
		task?.cancel(with: .internalServerError, reason: nil)
		task = nil
		isResuming = false
		guard resumeSession != nil else {
			isClosed = true
			continuation.yield(.closed(reason))
			continuation.finish()
			session.invalidateAndCancel()
			return
		}
		continuation.yield(.reconnecting)
		reconnectTask = Task { [weak self] in await self?.reconnectLoop() }
	}

	private func reconnectLoop() async {
		let started = ContinuousClock.now
		var attempt = 0
		while !isClosed, !Task.isCancelled {
			if ContinuousClock.now - started > timing.giveUpResumeAfter { break }
			let wait = timing.resumeBackoff.jitteredDelay(beforeAttempt: attempt + 1)
			attempt += 1
			try? await Task.sleep(for: .seconds(wait))
			if isClosed || Task.isCancelled { return }
			guard let saved = resumeSession else { break }
			guard let socket = try? await openSocket() else { continue }
			if isClosed {
				socket.cancel(with: .normalClosure, reason: nil)
				return
			}
			task = socket
			isResuming = true
			startLoops(for: socket)
			reconnectTask = nil
			if let text = try? ProtocolCodec.encode(.resumeRoom(code: saved.code, token: saved.token)) {
				try? await socket.send(.string(text))
			}
			return
		}
		guard !isClosed else { return }
		reconnectTask = nil
		resumeSession = nil
		continuation.yield(.resumeFailed)
		close()
	}

	private static func ping(_ socket: URLSessionWebSocketTask) async throws {
		try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
			socket.sendPing { error in
				if let error { cont.resume(throwing: error) } else { cont.resume() }
			}
		}
	}
}
