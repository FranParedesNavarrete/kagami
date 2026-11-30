// Politica de recuperacion de la conexion P2P en el EMISOR (el que ofrece).
//
// Un parpadeo de Wi-Fi deja el RTCPeerConnection en "disconnected" y, si
// dura, en "failed". Lo correcto es un ICE restart REAL sobre el mismo
// peer connection (createOffer({iceRestart:true}): candidatos nuevos,
// mismas pistas, mismo DTLS) — el decodificador de la tele no se entera.
// Reconstruir el peer connection entero (lo que hace el "restart-ice" que
// manda la pantalla por un atasco de decodificador) reinicia la cadena de
// decodificacion de la tele, y para un problema de red es matar moscas a
// canonazos. Aqui la reconstruccion queda como ULTIMO recurso: solo si
// varios ICE restarts seguidos no devuelven la conexion.
//
// El controlador no sabe de WebRTC: recibe cambios de estado y llama a
// callbacks, para poder probarlo con temporizadores falsos.
export const DISCONNECTED_GRACE_MS = 3_000;
export const RESTART_RETRY_MS = 10_000;
export const MAX_ICE_RESTARTS = 3;

export type RecoveryPcState =
	| "new"
	| "connecting"
	| "connected"
	| "disconnected"
	| "failed"
	| "closed";

interface Options {
	onRestartIce: () => void;
	onFullRebuild: () => void;
}

export class IceRecoveryController {
	private state: RecoveryPcState = "new";
	private graceTimer: ReturnType<typeof setTimeout> | null = null;
	private retryTimer: ReturnType<typeof setTimeout> | null = null;
	private attempts = 0;

	constructor(private readonly options: Options) {}

	onStateChange(state: RecoveryPcState): void {
		this.state = state;
		if (state === "connected" || state === "closed") {
			this.reset();
			return;
		}
		if (state === "failed") {
			this.clearGrace();
			if (!this.retryTimer) this.attempt();
			return;
		}
		if (state === "disconnected" && !this.graceTimer && !this.retryTimer) {
			this.graceTimer = setTimeout(() => {
				this.graceTimer = null;
				if (this.state === "disconnected" || this.state === "failed")
					this.attempt();
			}, DISCONNECTED_GRACE_MS);
		}
	}

	// La señalizacion volvio (resume-room, peer-resumed): un restart que se
	// mando mientras el WebSocket estaba caido se perdio por el camino, asi
	// que si la conexion sigue mal se reintenta ya, sin esperar al temporizador.
	signalingRestored(): void {
		if (this.state === "disconnected" || this.state === "failed") {
			this.clearGrace();
			this.attempt();
		}
	}

	dispose(): void {
		this.state = "closed";
		this.reset();
	}

	private attempt(): void {
		this.clearRetry();
		this.attempts += 1;
		if (this.attempts > MAX_ICE_RESTARTS) {
			this.reset();
			this.options.onFullRebuild();
			return;
		}
		this.options.onRestartIce();
		this.retryTimer = setTimeout(() => {
			this.retryTimer = null;
			if (this.state !== "connected" && this.state !== "closed") this.attempt();
		}, RESTART_RETRY_MS);
	}

	private clearGrace(): void {
		if (this.graceTimer) clearTimeout(this.graceTimer);
		this.graceTimer = null;
	}

	private clearRetry(): void {
		if (this.retryTimer) clearTimeout(this.retryTimer);
		this.retryTimer = null;
	}

	private reset(): void {
		this.clearGrace();
		this.clearRetry();
		this.attempts = 0;
	}
}
