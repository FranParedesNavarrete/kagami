import { ClientMessageSchema, type ServerMessage } from "@kagami/shared";
import type { FastifyInstance } from "fastify";
import { logger } from "../lib/logger.js";
import type { Peer, Role, RoomService } from "../services/roomService.js";
import { Heartbeat, WS_PING_INTERVAL_MS } from "./heartbeat.js";

// Codigos de cierre que significan "me voy yo": 1000 (normal), 1001 (la
// pestaña se cierra o navega) y 1005 (close() sin codigo). Cualquier otro
// — sobre todo 1006, cierre anormal sin trama de cierre: corte de red,
// portatil dormido, o el terminate() del heartbeat — es un corte y entra
// en la ventana de gracia (SPECS.md §6.1).
function isDeliberateClose(code: number): boolean {
	return code === 1000 || code === 1001 || code === 1005;
}

function parseJson(raw: string): unknown {
	try {
		return JSON.parse(raw);
	} catch {
		return null;
	}
}

// join/offer/answer/ice/leave en un unico socket por conexion. El rol
// (screen/sender) y la sala se fijan en el primer mensaje valido
// (create-room o join-room) y ya no cambian para esa conexion.
export function registerSignaling(
	app: FastifyInstance,
	rooms: RoomService,
	pingIntervalMs: number = WS_PING_INTERVAL_MS,
): void {
	const heartbeat = new Heartbeat();
	heartbeat.start(pingIntervalMs);
	app.addHook("onClose", async () => heartbeat.stop());

	app.get("/ws", { websocket: true }, (socket) => {
		let code: string | null = null;
		let role: Role | null = null;
		heartbeat.track(socket);

		const send = (message: ServerMessage) => {
			if (socket.readyState === socket.OPEN)
				socket.send(JSON.stringify(message));
		};
		// Identidad de ESTA conexion ante RoomService: lo que permite que
		// el cierre tardio de un socket ya sustituido por una reanudacion
		// no tumbe al nuevo.
		const peer: Peer = { send };

		socket.on("message", (raw: Buffer) => {
			const parsed = ClientMessageSchema.safeParse(parseJson(raw.toString()));
			if (!parsed.success) {
				logger.warn(
					{ issues: parsed.error.issues },
					"rejected invalid ws message",
				);
				send({
					type: "error",
					code: "invalid-message",
					message: "invalid message",
				});
				return;
			}
			const msg = parsed.data;

			switch (msg.type) {
				case "create-room": {
					const created = rooms.createRoom(peer);
					code = created.code;
					role = "screen";
					send({
						type: "room-created",
						code: created.code,
						expiresInMs: created.expiresInMs,
						resumeToken: created.resumeToken,
					});
					break;
				}
				case "join-room": {
					const result = rooms.joinRoom(msg.code, peer);
					if (!result.ok) {
						send({
							type: "error",
							code: result.reason,
							message: `room ${result.reason}`,
						});
						return;
					}
					code = msg.code;
					role = "sender";
					send({ type: "room-joined", resumeToken: result.resumeToken });
					// Reconexion a una sala que quedo "pantalla sola" durante un
					// cast (SPECS.md §6): antes que nada mas, decirle al emisor
					// que reconecto que hay algo en marcha y en que punto va —
					// nunca dejarlo mostrando datos inventados.
					if (result.resumed) {
						send({ type: "cast-resumed", label: result.resumed.label });
						if (result.resumed.status) {
							send({ type: "cast-status", ...result.resumed.status });
						}
					}
					break;
				}
				case "resume-room": {
					const result = rooms.resumeRoom(msg.code, msg.token, peer);
					if (!result.ok) {
						// Mismo error para "no existe" y "token malo": no se
						// revela cual de los dos es.
						logger.warn({ code: msg.code }, "rejected resume-room");
						send({
							type: "error",
							code: result.reason,
							message: `room ${result.reason}`,
						});
						return;
					}
					code = msg.code;
					role = result.role;
					send({
						type: "room-resumed",
						role: result.role,
						paired: result.paired,
						expiresInMs: result.expiresInMs,
					});
					if (result.resumed) {
						send({ type: "cast-resumed", label: result.resumed.label });
						if (result.resumed.status) {
							send({ type: "cast-status", ...result.resumed.status });
						}
					}
					break;
				}
				case "ping":
					send({ type: "pong" });
					break;
				case "set-jitter-target":
					if (code && role)
						rooms.relay(code, role, { type: "set-jitter-target", ms: msg.ms });
					break;
				case "offer":
					if (code && role)
						rooms.relay(code, role, { type: "offer", sdp: msg.sdp });
					break;
				case "answer":
					if (code && role)
						rooms.relay(code, role, { type: "answer", sdp: msg.sdp });
					break;
				case "ice":
					if (code && role)
						rooms.relay(code, role, { type: "ice", candidate: msg.candidate });
					break;
				case "restart-ice":
					if (code && role) rooms.relay(code, role, { type: "restart-ice" });
					break;
				case "set-aspect-mode":
					if (code && role)
						rooms.relay(code, role, {
							type: "set-aspect-mode",
							mode: msg.mode,
						});
					break;
				case "cast-url":
					if (code && role) {
						rooms.relay(code, role, { type: "cast-url", url: msg.url });
						rooms.markCasting(code, msg.url);
					}
					break;
				case "cast-play":
					if (code && role) rooms.relay(code, role, { type: "cast-play" });
					break;
				case "cast-pause":
					if (code && role) rooms.relay(code, role, { type: "cast-pause" });
					break;
				case "cast-seek":
					if (code && role)
						rooms.relay(code, role, {
							type: "cast-seek",
							positionSec: msg.positionSec,
						});
					break;
				case "cast-volume":
					if (code && role)
						rooms.relay(code, role, {
							type: "cast-volume",
							volume: msg.volume,
						});
					break;
				case "cast-status":
					if (code && role)
						rooms.relay(code, role, {
							type: "cast-status",
							currentTimeSec: msg.currentTimeSec,
							durationSec: msg.durationSec,
							paused: msg.paused,
							ended: msg.ended,
							volume: msg.volume,
							errorMessage: msg.errorMessage,
						});
					break;
				case "leave":
					if (code && role) rooms.leave(code, role, peer);
					code = null;
					role = null;
					break;
			}
		});

		socket.on("close", (closeCode: number) => {
			heartbeat.untrack(socket);
			if (!code || !role) return;
			if (isDeliberateClose(closeCode)) rooms.leave(code, role, peer);
			else rooms.connectionLost(code, role, peer);
		});
	});
}
