// Ping/pong de protocolo (RFC 6455) para detectar sockets muertos. Un
// corte de Wi-Fi no siempre llega al server como un cierre: sin esto la
// conexion de una tele que se fue sigue "viva" para el server durante
// minutos, y el otro lado no se entera de que su par no esta (ni arranca
// la ventana de gracia de roomService.connectionLost).
//
// El algoritmo es el clasico: en cada tick, el socket que no contesto al
// ping del tick anterior se termina (terminate() → cierre anormal 1006,
// que roomService trata como corte y no como salida deliberada); al
// resto se le marca "pendiente" y se le manda otro ping. Con el
// intervalo por defecto, un socket muerto se detecta en 20-40 s.
export const WS_PING_INTERVAL_MS = 20_000;

export interface HeartbeatSocket {
	ping(): void;
	terminate(): void;
	on(event: "pong", listener: () => void): unknown;
}

export class Heartbeat {
	private readonly pending = new Set<HeartbeatSocket>();
	private readonly all = new Set<HeartbeatSocket>();
	private timer: ReturnType<typeof setInterval> | null = null;

	track(socket: HeartbeatSocket): void {
		this.all.add(socket);
		socket.on("pong", () => this.pending.delete(socket));
	}

	untrack(socket: HeartbeatSocket): void {
		this.all.delete(socket);
		this.pending.delete(socket);
	}

	// Un tick del barrido; publico para probarlo sin temporizadores reales.
	sweep(): void {
		for (const socket of [...this.all]) {
			if (this.pending.has(socket)) {
				this.untrack(socket);
				socket.terminate();
				continue;
			}
			this.pending.add(socket);
			try {
				socket.ping();
			} catch {
				// El socket ya no esta abierto: su "close" lo limpiara.
			}
		}
	}

	start(intervalMs: number = WS_PING_INTERVAL_MS): void {
		if (this.timer) return;
		this.timer = setInterval(() => this.sweep(), intervalMs);
		// Que este intervalo no sea motivo por si solo para mantener vivo
		// el proceso (ni un test).
		this.timer.unref();
	}

	stop(): void {
		if (this.timer) clearInterval(this.timer);
		this.timer = null;
	}
}
