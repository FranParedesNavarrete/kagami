import {
	type ClientMessage,
	PEER_GRACE_TTL_MS,
	type ServerMessage,
	ServerMessageSchema,
} from "@kagami/shared";
import { useCallback, useEffect, useRef, useState } from "react";

// "reconnecting": el WebSocket se cayo teniendo una sala — se intenta
// volver y reanudarla (SPECS.md §6.1). "connecting" cubre la primera
// conexion y el reintento cuando no hay sala que reanudar.
export type WsStatus = "connecting" | "open" | "reconnecting" | "closed";

// Evento local, nunca viaja por el cable: la reanudacion no fue posible
// (el server ya no tiene la sala, o no se logro reconectar dentro de su
// ventana de gracia). La vista decide que hacer: la pantalla pide una sala
// nueva, el emisor da la sesion por terminada.
export type SignalingEvent = ServerMessage | { type: "resume-failed" };

// Latido de aplicacion: los ping/pong de protocolo del server no son
// visibles desde JS, asi que un socket a medio morir (TCP abierto, nadie
// al otro lado tras un corte de Wi-Fi) no se detectaba hasta que el
// sistema operativo se cansaba, minutos despues. Con esto se detecta en
// ~25 s y se reconecta dentro de la ventana de gracia del server.
const PING_INTERVAL_MS = 10_000;
const DEAD_AFTER_MS = 25_000;
// Con la ventana de gracia del server agotada no tiene sentido seguir
// intentando reanudar: la sala ya no existe.
const GIVE_UP_RESUME_MS = PEER_GRACE_TTL_MS + 15_000;
const BACKOFF_BASE_MS = 500;
const BACKOFF_MAX_MS = 5_000;

export function backoffDelayMs(attempt: number, random = Math.random): number {
	const base = Math.min(BACKOFF_MAX_MS, BACKOFF_BASE_MS * 2 ** attempt);
	// +-25% de jitter para que una tele y un Mac que perdieron el Wi-Fi a la
	// vez no reintenten sincronizados.
	return Math.round(base * (0.75 + random() * 0.5));
}

function wsUrl(): string {
	const proto = location.protocol === "https:" ? "wss" : "ws";
	return `${proto}://${location.host}/ws`;
}

interface Session {
	code: string;
	token: string;
}

// Capa fina sobre el WebSocket: valida cada mensaje entrante contra el
// esquema compartido (CODESTYLE.md §2 — un mensaje invalido se descarta,
// nunca se procesa "a ver si cuela") y reparte a quien se haya suscrito.
// Ademas, si el socket se cae con una sala abierta, reconecta con
// backoff y reanuda la MISMA sala con el token que el server dio al
// crearla/unirse (resume-room) — el video P2P puede seguir vivo aunque la
// señalizacion parpadee, no hay motivo para tirar la sesion.
export function useSignaling() {
	const [status, setStatus] = useState<WsStatus>("connecting");
	const wsRef = useRef<WebSocket | null>(null);
	const listenersRef = useRef(new Set<(msg: SignalingEvent) => void>());
	const sessionRef = useRef<Session | null>(null);
	const pendingJoinCodeRef = useRef<string | null>(null);
	const resumingRef = useRef(false);

	useEffect(() => {
		let disposed = false;
		let attempt = 0;
		let lostSince: number | null = null;
		let lastRxAt = Date.now();
		let reconnectTimer: ReturnType<typeof setTimeout> | null = null;
		let pingTimer: ReturnType<typeof setInterval> | null = null;
		sessionRef.current = null;
		pendingJoinCodeRef.current = null;
		resumingRef.current = false;

		const emit = (event: SignalingEvent) => {
			for (const listener of listenersRef.current) listener(event);
		};

		const stopPing = () => {
			if (pingTimer) clearInterval(pingTimer);
			pingTimer = null;
		};

		const detach = (ws: WebSocket) => {
			ws.onopen = null;
			ws.onmessage = null;
			ws.onclose = null;
			ws.onerror = null;
		};

		const scheduleReconnect = () => {
			if (disposed || reconnectTimer) return;
			reconnectTimer = setTimeout(() => {
				reconnectTimer = null;
				connect();
			}, backoffDelayMs(attempt));
			attempt += 1;
		};

		// Punto unico por el que pasa toda perdida de socket (cierre,
		// error, latido sin respuesta).
		const onLost = (ws: WebSocket) => {
			if (disposed || wsRef.current !== ws) return;
			detach(ws);
			try {
				ws.close();
			} catch {
				// ya cerrado
			}
			stopPing();
			resumingRef.current = false;
			const now = Date.now();
			if (lostSince === null) lostSince = now;
			if (sessionRef.current && now - lostSince > GIVE_UP_RESUME_MS) {
				sessionRef.current = null;
				emit({ type: "resume-failed" });
			}
			setStatus(sessionRef.current ? "reconnecting" : "connecting");
			scheduleReconnect();
		};

		const connect = () => {
			if (disposed) return;
			const ws = new WebSocket(wsUrl());
			wsRef.current = ws;

			ws.onopen = () => {
				attempt = 0;
				lastRxAt = Date.now();
				const session = sessionRef.current;
				if (session) {
					resumingRef.current = true;
					ws.send(
						JSON.stringify({
							type: "resume-room",
							code: session.code,
							token: session.token,
						} satisfies ClientMessage),
					);
				} else {
					lostSince = null;
					setStatus("open");
				}
				stopPing();
				pingTimer = setInterval(() => {
					if (ws.readyState !== WebSocket.OPEN) return;
					if (Date.now() - lastRxAt > DEAD_AFTER_MS) {
						onLost(ws);
						return;
					}
					ws.send(JSON.stringify({ type: "ping" } satisfies ClientMessage));
				}, PING_INTERVAL_MS);
			};
			ws.onclose = () => onLost(ws);
			ws.onerror = () => onLost(ws);
			ws.onmessage = (ev) => {
				lastRxAt = Date.now();
				let raw: unknown;
				try {
					raw = JSON.parse(ev.data);
				} catch {
					return;
				}
				const parsed = ServerMessageSchema.safeParse(raw);
				if (!parsed.success) {
					console.warn("dropped invalid server message", parsed.error.issues);
					return;
				}
				const msg = parsed.data;
				switch (msg.type) {
					case "pong":
						return;
					case "room-created":
						sessionRef.current = msg.resumeToken
							? { code: msg.code, token: msg.resumeToken }
							: null;
						break;
					case "room-joined":
						sessionRef.current =
							msg.resumeToken && pendingJoinCodeRef.current
								? { code: pendingJoinCodeRef.current, token: msg.resumeToken }
								: null;
						pendingJoinCodeRef.current = null;
						break;
					case "room-resumed":
						resumingRef.current = false;
						lostSince = null;
						setStatus("open");
						break;
					case "screen-alone-expired":
						sessionRef.current = null;
						break;
					case "error":
						if (resumingRef.current) {
							// La reanudacion fue rechazada (sala caducada o token que
							// ya no vale): no es un error para la vista, es el fin de
							// la sesion anterior.
							resumingRef.current = false;
							sessionRef.current = null;
							lostSince = null;
							setStatus("open");
							emit({ type: "resume-failed" });
							return;
						}
						break;
				}
				emit(msg);
			};
		};

		// Al volver la red o la pestaña no hay por que esperar al backoff.
		const retryNow = () => {
			const ws = wsRef.current;
			if (disposed || (ws && ws.readyState === WebSocket.OPEN)) return;
			if (reconnectTimer) clearTimeout(reconnectTimer);
			reconnectTimer = null;
			if (ws && ws.readyState === WebSocket.CONNECTING) return;
			attempt = 0;
			connect();
		};
		const onVisible = () => {
			if (document.visibilityState === "visible") retryNow();
		};
		window.addEventListener("online", retryNow);
		document.addEventListener("visibilitychange", onVisible);

		connect();

		return () => {
			disposed = true;
			window.removeEventListener("online", retryNow);
			document.removeEventListener("visibilitychange", onVisible);
			if (reconnectTimer) clearTimeout(reconnectTimer);
			stopPing();
			const ws = wsRef.current;
			if (ws) {
				detach(ws);
				ws.close();
			}
		};
	}, []);

	// Devuelve false si el mensaje no salio (socket caido o reanudacion sin
	// confirmar): los mensajes de señalizacion perdidos en un corte no se
	// encolan — tras reanudar, cada lado vuelve a negociar lo que haga falta
	// (ICE restart) en vez de reproducir ofertas viejas.
	const send = useCallback((message: ClientMessage): boolean => {
		if (message.type === "leave" || message.type === "create-room") {
			sessionRef.current = null;
		}
		if (message.type === "join-room") {
			pendingJoinCodeRef.current = message.code;
		}
		const ws = wsRef.current;
		if (!ws || ws.readyState !== WebSocket.OPEN) return false;
		if (resumingRef.current && message.type !== "leave") return false;
		ws.send(JSON.stringify(message));
		return true;
	}, []);

	const subscribe = useCallback((listener: (msg: SignalingEvent) => void) => {
		listenersRef.current.add(listener);
		return () => {
			listenersRef.current.delete(listener);
		};
	}, []);

	return { status, send, subscribe };
}
