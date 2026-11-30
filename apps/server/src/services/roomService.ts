import { randomBytes, timingSafeEqual } from "node:crypto";
import {
	PEER_GRACE_TTL_MS,
	ROOM_TTL_MS,
	SCREEN_ALONE_TTL_MS,
	type ServerMessage,
	generateRoomCode,
} from "@kagami/shared";

export type Role = "screen" | "sender";

export interface Peer {
	send(message: ServerMessage): void;
}

interface CastStatusSnapshot {
	currentTimeSec: number;
	durationSec: number | null;
	paused: boolean;
	ended: boolean;
	volume: number;
	errorMessage: string | null;
}

interface Room {
	code: string;
	// null = su WebSocket se perdio y esta en ventana de gracia
	// (PEER_GRACE_TTL_MS), a la espera de "resume-room" con su token.
	screen: Peer | null;
	sender: Peer | null;
	// Tokens de reanudacion (SPECS.md §6.1), uno por lado. El del emisor
	// se renueva en cada joinRoom: el de un emisor anterior deja de valer.
	screenToken: string;
	senderToken: string | null;
	expiryTimer: ReturnType<typeof setTimeout> | null;
	expiresAt: number;
	screenGraceTimer: ReturnType<typeof setTimeout> | null;
	senderGraceTimer: ReturnType<typeof setTimeout> | null;
	// SPECS.md §6: solo el cast necesita esto. El espejo nunca lo marca —
	// ahi el emisor ES la fuente del video, y su marcha sigue matando la
	// sala como siempre. Una vez a true, no vuelve a false: no hay UI que
	// permita "dejar de castear" sin cerrar la sala.
	isCasting: boolean;
	lastCastLabel: string | null;
	lastCastStatus: CastStatusSnapshot | null;
}

type CastResumeInfo = {
	label: string;
	status: CastStatusSnapshot | null;
} | null;

export type JoinResult =
	| {
			ok: true;
			resumed: CastResumeInfo;
			resumeToken: string;
	  }
	| { ok: false; reason: "room-not-found" | "room-full" };

export type ResumeResult =
	| {
			ok: true;
			role: Role;
			paired: boolean;
			expiresInMs: number | null;
			resumed: CastResumeInfo;
	  }
	| { ok: false; reason: "room-not-found" };

function newToken(): string {
	return randomBytes(16).toString("hex");
}

function tokensMatch(expected: string | null, given: string): boolean {
	if (expected === null) return false;
	const a = Buffer.from(expected);
	const b = Buffer.from(given);
	return a.length === b.length && timingSafeEqual(a, b);
}

// Salas efimeras en memoria: un reinicio del server las borra y no pasa
// nada (SPECS.md §4.1).
//
// "Emparejada la sala, no admite mas emisores" (SPECS.md §6) sigue
// siendo cierto tal cual para el ESPEJO: si el emisor se va, la sala
// muere entera, un codigo usado no vuelve. Pero para el CAST hay una
// asimetria a proposito: el emisor durante un cast es solo un mando a
// distancia, no la fuente del video (que vive en la propia pantalla,
// sirviendose de una URL o de un fichero subido) — perderlo no tiene
// por que apagar nada. Mientras la fase sea "casting" Y LA PANTALLA
// SIGA CONECTADA, la sala sobrevive a que el emisor se desconecte (el
// caso real: bloquear el iPhone) en un estado de "pantalla sola" hasta
// SCREEN_ALONE_TTL_MS — el MISMO codigo puede reconectar en ese plazo
// y recupera el control con el estado real (nunca datos inventados,
// ver JoinResult.resumed). Si la propia pantalla se va, la sala muere
// siempre, cast o no — sin pantalla no hay donde reproducir nada.
//
// CORTES DE RED (SPECS.md §6.1): lo anterior vale para una salida
// DELIBERADA (mensaje "leave", o cierre limpio del WebSocket al cerrar la
// pestaña) — `leave()`. Un corte sin cierre limpio (un parpadeo del
// Wi-Fi, el portatil que se duerme, un socket muerto detectado por el
// ping del server) entra por `connectionLost()`: el video P2P puede
// seguir vivo aunque la señalizacion se haya caido, asi que matar la
// sala ahi tiraba una sesion sana. Se deja el lado en ventana de gracia
// (PEER_GRACE_TTL_MS) y solo quien presente el token de ese lado
// (`resumeRoom`) lo recupera. Pasada la ventana la sala muere y el
// codigo no vuelve a servir a nadie — ni al mismo emisor ni a otro.
export class RoomService {
	private readonly rooms = new Map<string, Room>();

	constructor(private readonly onRoomClosed?: (code: string) => void) {}

	createRoom(screen: Peer): {
		code: string;
		expiresInMs: number;
		resumeToken: string;
	} {
		let code = generateRoomCode();
		while (this.rooms.has(code)) {
			code = generateRoomCode();
		}
		const room: Room = {
			code,
			screen,
			sender: null,
			screenToken: newToken(),
			senderToken: null,
			expiryTimer: setTimeout(() => this.expireUnpaired(code), ROOM_TTL_MS),
			expiresAt: Date.now() + ROOM_TTL_MS,
			screenGraceTimer: null,
			senderGraceTimer: null,
			isCasting: false,
			lastCastLabel: null,
			lastCastStatus: null,
		};
		this.rooms.set(code, room);
		return {
			code,
			expiresInMs: ROOM_TTL_MS,
			resumeToken: room.screenToken,
		};
	}

	joinRoom(code: string, sender: Peer): JoinResult {
		const room = this.rooms.get(code);
		if (!room) return { ok: false, reason: "room-not-found" };
		// El hueco del emisor sigue reservado durante su ventana de gracia:
		// sin token, nadie mas puede colarse en esa sala.
		if (room.sender || room.senderGraceTimer)
			return { ok: false, reason: "room-full" };
		// Sin pantalla (en su ventana de gracia) no hay a quien avisar ni
		// con quien emparejar: se trata como sala no disponible.
		if (!room.screen) return { ok: false, reason: "room-not-found" };

		room.sender = sender;
		room.senderToken = newToken();
		if (room.expiryTimer) {
			clearTimeout(room.expiryTimer);
			room.expiryTimer = null;
		}
		room.screen.send({ type: "peer-joined" });
		// Reconexion a una sala que quedo en "pantalla sola" durante un
		// cast: quien se une ahora no tiene forma de saber que ya hay algo
		// en marcha ni en que punto va — se le manda antes de que nada mas.
		const resumed = room.isCasting
			? { label: room.lastCastLabel ?? "", status: room.lastCastStatus }
			: null;
		return { ok: true, resumed, resumeToken: room.senderToken };
	}

	// Recupera un lado de la sala con el token que el server le dio. Tomar
	// el relevo vale aunque el server aun no se haya enterado de que el
	// socket viejo murio (un corte de Wi-Fi no siempre cierra el TCP de
	// inmediato): el viejo queda desplazado y su "close" posterior se
	// ignora (ver leave/connectionLost, que comparan el Peer).
	resumeRoom(code: string, token: string, peer: Peer): ResumeResult {
		const room = this.rooms.get(code);
		if (!room) return { ok: false, reason: "room-not-found" };

		if (tokensMatch(room.screenToken, token)) {
			room.screen = peer;
			if (room.screenGraceTimer) clearTimeout(room.screenGraceTimer);
			room.screenGraceTimer = null;
			room.sender?.send({ type: "peer-resumed" });
			const paired = room.sender !== null || room.senderGraceTimer !== null;
			return {
				ok: true,
				role: "screen",
				paired,
				expiresInMs: paired ? null : Math.max(0, room.expiresAt - Date.now()),
				resumed: null,
			};
		}

		if (tokensMatch(room.senderToken, token)) {
			room.sender = peer;
			if (room.senderGraceTimer) clearTimeout(room.senderGraceTimer);
			room.senderGraceTimer = null;
			if (room.expiryTimer) {
				clearTimeout(room.expiryTimer);
				room.expiryTimer = null;
			}
			room.screen?.send({ type: "peer-resumed" });
			return {
				ok: true,
				role: "sender",
				paired: true,
				expiresInMs: null,
				resumed: room.isCasting
					? { label: room.lastCastLabel ?? "", status: room.lastCastStatus }
					: null,
			};
		}

		return { ok: false, reason: "room-not-found" };
	}

	relay(code: string, from: Role, message: ServerMessage): void {
		const room = this.rooms.get(code);
		if (!room) return;
		if (message.type === "cast-status") {
			const { type: _type, ...status } = message;
			room.lastCastStatus = status;
		}
		const target = from === "screen" ? room.sender : room.screen;
		target?.send(message);
	}

	// Llamado por quien gestiona el cast (WS "cast-url", o el endpoint
	// HTTP de subida de fichero) en cuanto la pantalla recibe algo que
	// reproducir. Fija la etiqueta para poder reconstruir la UI del
	// emisor si reconecta despues.
	markCasting(code: string, label: string): void {
		const room = this.rooms.get(code);
		if (!room) return;
		room.isCasting = true;
		room.lastCastLabel = label;
	}

	isCasting(code: string): boolean {
		return this.rooms.get(code)?.isCasting ?? false;
	}

	sendToScreen(code: string, message: ServerMessage): void {
		this.rooms.get(code)?.screen?.send(message);
	}

	sendToSender(code: string, message: ServerMessage): void {
		this.rooms.get(code)?.sender?.send(message);
	}

	// Salida DELIBERADA de un lado (mensaje "leave" o cierre limpio del
	// WebSocket). `peer` es la conexion que se va: si ya fue sustituida por
	// una reanudacion (resumeRoom), su cierre tardio no debe tumbar a la
	// nueva — sin `peer` (llamadas internas y tests) se aplica siempre.
	leave(code: string, from: Role, peer?: Peer): void {
		const room = this.rooms.get(code);
		if (!room) return;
		if (peer && (from === "screen" ? room.screen : room.sender) !== peer)
			return;
		if (room.expiryTimer) clearTimeout(room.expiryTimer);

		// La pantalla se va: no hay donde reproducir nada, la sala muere
		// siempre, cast o espejo. Es la misma regla de antes.
		if (from === "screen") {
			room.sender?.send({ type: "peer-left" });
			this.closeRoom(code);
			return;
		}

		// El emisor se va durante un espejo: sigue matando la sala, el
		// emisor ES la fuente del video (comportamiento sin cambios).
		if (!room.isCasting) {
			room.screen?.send({ type: "peer-left" });
			this.closeRoom(code);
			return;
		}

		// El emisor se va durante un cast: la pantalla sigue reproduciendo
		// (ScreenView ignora "peer-left" mientras la fase sea "casting" —
		// a proposito, es justo la ventaja del cast). La sala NO muere
		// todavia: queda en "pantalla sola" con una ventana para reconectar
		// con el mismo codigo.
		room.sender = null;
		room.screen?.send({ type: "peer-left" });
		room.expiryTimer = setTimeout(
			() => this.expireScreenAlone(code),
			SCREEN_ALONE_TTL_MS,
		);
	}

	// Se perdio el WebSocket de un lado SIN cierre limpio (SPECS.md §6.1).
	// En cast, el emisor ya tiene su propia ventana (leave → pantalla sola,
	// 30 min). Para el resto — el emisor de un espejo y la pantalla en
	// cualquier fase — se abre PEER_GRACE_TTL_MS en la que el mismo lado
	// puede volver con su token, y el otro lado se entera de que no es una
	// salida definitiva ("peer-disconnected", no "peer-left").
	connectionLost(code: string, from: Role, peer: Peer): void {
		const room = this.rooms.get(code);
		if (!room) return;
		if ((from === "screen" ? room.screen : room.sender) !== peer) return;

		if (from === "sender" && room.isCasting) {
			this.leave(code, from, peer);
			return;
		}

		const timer = setTimeout(
			() => this.expireGrace(code, from),
			PEER_GRACE_TTL_MS,
		);
		if (from === "screen") {
			room.screen = null;
			room.screenGraceTimer = timer;
			room.sender?.send({
				type: "peer-disconnected",
				graceMs: PEER_GRACE_TTL_MS,
			});
		} else {
			room.sender = null;
			room.senderGraceTimer = timer;
			room.screen?.send({
				type: "peer-disconnected",
				graceMs: PEER_GRACE_TTL_MS,
			});
		}
	}

	has(code: string): boolean {
		return this.rooms.has(code);
	}

	private closeRoom(code: string): void {
		const room = this.rooms.get(code);
		if (room) {
			for (const timer of [
				room.expiryTimer,
				room.screenGraceTimer,
				room.senderGraceTimer,
			]) {
				if (timer) clearTimeout(timer);
			}
		}
		this.rooms.delete(code);
		this.onRoomClosed?.(code);
	}

	private expireUnpaired(code: string): void {
		const room = this.rooms.get(code);
		// Ya emparejada (o el emisor esta en su ventana de gracia): no
		// caduca por esta via.
		if (!room || room.sender || room.senderGraceTimer) return;
		this.closeRoom(code);
	}

	// Se cumplio la ventana de gracia de un lado sin que volviera: la sala
	// muere de verdad y el que queda lo sabe con "peer-left" (el mismo
	// mensaje que ya significa "la sala ha muerto" para ambas vistas).
	private expireGrace(code: string, side: Role): void {
		const room = this.rooms.get(code);
		if (!room) return;
		if (side === "screen") {
			if (room.screen) return; // volvio justo a tiempo
			room.sender?.send({ type: "peer-left" });
		} else {
			if (room.sender) return;
			room.screen?.send({ type: "peer-left" });
		}
		this.closeRoom(code);
	}

	// Se cumplio la ventana de "pantalla sola" sin que nadie reconectara
	// con el mismo codigo: esta vez la sala muere de verdad, y a
	// diferencia de un "peer-left" normal la pantalla debe darse por
	// enterada (volver a un codigo nuevo) — por eso es un mensaje aparte,
	// "screen-alone-expired", no otro "peer-left" que ScreenView
	// ignoraria durante el cast.
	private expireScreenAlone(code: string): void {
		const room = this.rooms.get(code);
		if (!room || room.sender || room.senderGraceTimer) return; // alguien reconecto ya, nada que hacer
		room.screen?.send({ type: "screen-alone-expired" });
		this.closeRoom(code);
	}
}
