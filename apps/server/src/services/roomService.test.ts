import {
	PEER_GRACE_TTL_MS,
	ROOM_TTL_MS,
	SCREEN_ALONE_TTL_MS,
} from "@kagami/shared";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { type Peer, RoomService } from "./roomService.js";

function fakePeer(): Peer & { send: ReturnType<typeof vi.fn> } {
	return { send: vi.fn() };
}

describe("RoomService", () => {
	beforeEach(() => {
		vi.useFakeTimers();
	});

	afterEach(() => {
		vi.useRealTimers();
	});

	it("creates a room and lets a sender join it", () => {
		const rooms = new RoomService();
		const screen = fakePeer();
		const { code } = rooms.createRoom(screen);

		const sender = fakePeer();
		const result = rooms.joinRoom(code, sender);

		expect(result.ok).toBe(true);
		expect(screen.send).toHaveBeenCalledWith({ type: "peer-joined" });
	});

	it("rejects joining a code that does not exist", () => {
		const rooms = new RoomService();
		const result = rooms.joinRoom("ZZZZ", fakePeer());
		expect(result).toEqual({ ok: false, reason: "room-not-found" });
	});

	it("does not admit a second sender once paired", () => {
		const rooms = new RoomService();
		const { code } = rooms.createRoom(fakePeer());
		rooms.joinRoom(code, fakePeer());

		const secondSender = fakePeer();
		const result = rooms.joinRoom(code, secondSender);

		expect(result).toEqual({ ok: false, reason: "room-full" });
		expect(secondSender.send).not.toHaveBeenCalled();
	});

	it("expires an unpaired room after the TTL", () => {
		const rooms = new RoomService();
		const { code } = rooms.createRoom(fakePeer());

		vi.advanceTimersByTime(ROOM_TTL_MS + 1);

		expect(rooms.has(code)).toBe(false);
		expect(rooms.joinRoom(code, fakePeer())).toEqual({
			ok: false,
			reason: "room-not-found",
		});
	});

	it("does not expire a paired room after the TTL", () => {
		const rooms = new RoomService();
		const { code } = rooms.createRoom(fakePeer());
		rooms.joinRoom(code, fakePeer());

		vi.advanceTimersByTime(ROOM_TTL_MS * 3);

		expect(rooms.has(code)).toBe(true);
	});

	it("relays a message from the sender to the screen", () => {
		const rooms = new RoomService();
		const screen = fakePeer();
		const { code } = rooms.createRoom(screen);
		rooms.joinRoom(code, fakePeer());

		rooms.relay(code, "sender", {
			type: "offer",
			sdp: { type: "offer", sdp: "v=0" },
		});

		expect(screen.send).toHaveBeenCalledWith({
			type: "offer",
			sdp: { type: "offer", sdp: "v=0" },
		});
	});

	it("relays a restart-ice request from the screen to the sender", () => {
		const rooms = new RoomService();
		const sender = fakePeer();
		const { code } = rooms.createRoom(fakePeer());
		rooms.joinRoom(code, sender);

		rooms.relay(code, "screen", { type: "restart-ice" });

		expect(sender.send).toHaveBeenCalledWith({ type: "restart-ice" });
	});

	it("relays a message from the screen to the sender", () => {
		const rooms = new RoomService();
		const sender = fakePeer();
		const { code } = rooms.createRoom(fakePeer());
		rooms.joinRoom(code, sender);

		rooms.relay(code, "screen", {
			type: "answer",
			sdp: { type: "answer", sdp: "v=0" },
		});

		expect(sender.send).toHaveBeenCalledWith({
			type: "answer",
			sdp: { type: "answer", sdp: "v=0" },
		});
	});

	it("does nothing when relaying to a room with no peer yet", () => {
		const rooms = new RoomService();
		const { code } = rooms.createRoom(fakePeer());
		expect(() =>
			rooms.relay(code, "screen", {
				type: "answer",
				sdp: { type: "answer", sdp: "v=0" },
			}),
		).not.toThrow();
	});

	it("notifies the other side and deletes the room when the sender leaves", () => {
		const rooms = new RoomService();
		const screen = fakePeer();
		const { code } = rooms.createRoom(screen);
		rooms.joinRoom(code, fakePeer());

		rooms.leave(code, "sender");

		expect(screen.send).toHaveBeenCalledWith({ type: "peer-left" });
		expect(rooms.has(code)).toBe(false);
	});

	it("notifies the other side and deletes the room when the screen leaves", () => {
		const rooms = new RoomService();
		const sender = fakePeer();
		const { code } = rooms.createRoom(fakePeer());
		rooms.joinRoom(code, sender);

		rooms.leave(code, "screen");

		expect(sender.send).toHaveBeenCalledWith({ type: "peer-left" });
		expect(rooms.has(code)).toBe(false);
	});

	it("does not reuse a code after its room is gone", () => {
		const rooms = new RoomService();
		const { code } = rooms.createRoom(fakePeer());
		rooms.joinRoom(code, fakePeer());
		rooms.leave(code, "sender");

		expect(rooms.joinRoom(code, fakePeer())).toEqual({
			ok: false,
			reason: "room-not-found",
		});
	});

	it("calls onRoomClosed with the code whenever a room truly closes", () => {
		const onRoomClosed = vi.fn();
		const rooms = new RoomService(onRoomClosed);
		const { code } = rooms.createRoom(fakePeer());
		rooms.joinRoom(code, fakePeer());
		rooms.leave(code, "sender");

		expect(onRoomClosed).toHaveBeenCalledWith(code);
		expect(onRoomClosed).toHaveBeenCalledTimes(1);
	});

	describe("asimetria del cast (SPECS.md §6)", () => {
		it("el emisor desconectandose durante un cast NO mata la sala", () => {
			const onRoomClosed = vi.fn();
			const rooms = new RoomService(onRoomClosed);
			const screen = fakePeer();
			const { code } = rooms.createRoom(screen);
			rooms.joinRoom(code, fakePeer());
			rooms.markCasting(code, "https://example.com/movie.mp4");

			rooms.leave(code, "sender");

			expect(rooms.has(code)).toBe(true);
			expect(onRoomClosed).not.toHaveBeenCalled();
			// la pantalla SI se entera (ScreenView decide ignorarlo durante
			// el cast, pero el mensaje se manda igual que siempre)
			expect(screen.send).toHaveBeenCalledWith({ type: "peer-left" });
		});

		it("el mismo codigo reconecta y recibe la etiqueta + el ultimo estado real", () => {
			const rooms = new RoomService();
			const screen = fakePeer();
			const { code } = rooms.createRoom(screen);
			rooms.joinRoom(code, fakePeer());
			rooms.markCasting(code, "movie.mp4");
			rooms.relay(code, "screen", {
				type: "cast-status",
				currentTimeSec: 42.5,
				durationSec: 120,
				paused: true,
				ended: false,
				volume: 0.6,
				errorMessage: null,
			});
			rooms.leave(code, "sender");

			const result = rooms.joinRoom(code, fakePeer());

			expect(result.ok).toBe(true);
			expect(result.ok && result.resumed).toEqual({
				label: "movie.mp4",
				status: {
					currentTimeSec: 42.5,
					durationSec: 120,
					paused: true,
					ended: false,
					volume: 0.6,
					errorMessage: null,
				},
			});
		});

		it("sin cast en marcha, reconectar no manda 'resumed' (comportamiento normal de espejo)", () => {
			const rooms = new RoomService();
			const { code } = rooms.createRoom(fakePeer());
			rooms.joinRoom(code, fakePeer());
			// espejo: el emisor yendose mata la sala, no hay "pantalla sola"
			rooms.leave(code, "sender");
			expect(rooms.has(code)).toBe(false);
		});

		it("la pantalla desconectandose SIEMPRE mata la sala, este casteando o no", () => {
			const rooms = new RoomService();
			const sender = fakePeer();
			const { code } = rooms.createRoom(fakePeer());
			rooms.joinRoom(code, sender);
			rooms.markCasting(code, "movie.mp4");

			rooms.leave(code, "screen");

			expect(rooms.has(code)).toBe(false);
			expect(sender.send).toHaveBeenCalledWith({ type: "peer-left" });
		});

		it("pasada la ventana de pantalla sola sin reconectar, la sala muere y la pantalla recibe screen-alone-expired", () => {
			const rooms = new RoomService();
			const screen = fakePeer();
			const { code } = rooms.createRoom(screen);
			rooms.joinRoom(code, fakePeer());
			rooms.markCasting(code, "movie.mp4");
			rooms.leave(code, "sender");

			vi.advanceTimersByTime(SCREEN_ALONE_TTL_MS + 1);

			expect(rooms.has(code)).toBe(false);
			expect(screen.send).toHaveBeenCalledWith({
				type: "screen-alone-expired",
			});
		});

		it("reconectar dentro de la ventana cancela el cierre por tiempo", () => {
			const rooms = new RoomService();
			const screen = fakePeer();
			const { code } = rooms.createRoom(screen);
			rooms.joinRoom(code, fakePeer());
			rooms.markCasting(code, "movie.mp4");
			rooms.leave(code, "sender");

			rooms.joinRoom(code, fakePeer());
			vi.advanceTimersByTime(SCREEN_ALONE_TTL_MS + 1);

			expect(rooms.has(code)).toBe(true);
			expect(screen.send).not.toHaveBeenCalledWith({
				type: "screen-alone-expired",
			});
		});
	});
	describe("ventana de gracia y reanudacion (SPECS.md §6.1)", () => {
		// Sala de espejo emparejada, con los tokens de cada lado.
		function pairedRoom() {
			const onRoomClosed = vi.fn();
			const rooms = new RoomService(onRoomClosed);
			const screen = fakePeer();
			const sender = fakePeer();
			const created = rooms.createRoom(screen);
			const joined = rooms.joinRoom(created.code, sender);
			if (!joined.ok) throw new Error("join failed");
			return {
				rooms,
				onRoomClosed,
				screen,
				sender,
				code: created.code,
				screenToken: created.resumeToken,
				senderToken: joined.resumeToken,
			};
		}

		it("emite tokens distintos por lado, y cada join renueva el del emisor", () => {
			const { rooms, code, screenToken, senderToken, sender } = pairedRoom();
			expect(screenToken).toMatch(/^[0-9a-f]{32}$/);
			expect(senderToken).toMatch(/^[0-9a-f]{32}$/);
			expect(senderToken).not.toBe(screenToken);

			rooms.markCasting(code, "movie.mp4");
			rooms.leave(code, "sender", sender);
			const second = rooms.joinRoom(code, fakePeer());
			expect(second.ok && second.resumeToken).toMatch(/^[0-9a-f]{32}$/);
			expect(second.ok && second.resumeToken).not.toBe(senderToken);
		});

		it("un corte del emisor en un espejo NO mata la sala: la pantalla recibe peer-disconnected, no peer-left", () => {
			const { rooms, onRoomClosed, screen, sender, code } = pairedRoom();

			rooms.connectionLost(code, "sender", sender);

			expect(rooms.has(code)).toBe(true);
			expect(onRoomClosed).not.toHaveBeenCalled();
			expect(screen.send).toHaveBeenCalledWith({
				type: "peer-disconnected",
				graceMs: PEER_GRACE_TTL_MS,
			});
			expect(screen.send).not.toHaveBeenCalledWith({ type: "peer-left" });
		});

		it("un corte de la pantalla tampoco mata la sala, y el emisor recibe peer-disconnected", () => {
			const { rooms, sender, screen, code } = pairedRoom();

			rooms.connectionLost(code, "screen", screen);

			expect(rooms.has(code)).toBe(true);
			expect(sender.send).toHaveBeenCalledWith({
				type: "peer-disconnected",
				graceMs: PEER_GRACE_TTL_MS,
			});
		});

		it("el emisor reanuda con su token dentro de la ventana, la pantalla recibe peer-resumed y la sala sigue", () => {
			const { rooms, screen, sender, code, senderToken } = pairedRoom();
			rooms.connectionLost(code, "sender", sender);
			vi.advanceTimersByTime(PEER_GRACE_TTL_MS - 1_000);

			const result = rooms.resumeRoom(code, senderToken, fakePeer());

			expect(result).toMatchObject({ ok: true, role: "sender", paired: true });
			expect(screen.send).toHaveBeenCalledWith({ type: "peer-resumed" });
			vi.advanceTimersByTime(PEER_GRACE_TTL_MS * 2);
			expect(rooms.has(code)).toBe(true);
		});

		it("la pantalla (que creo la sala) tambien reanuda con su token", () => {
			const { rooms, sender, screen, code, screenToken } = pairedRoom();
			rooms.connectionLost(code, "screen", screen);

			const newScreen = fakePeer();
			const result = rooms.resumeRoom(code, screenToken, newScreen);

			expect(result).toMatchObject({
				ok: true,
				role: "screen",
				paired: true,
				expiresInMs: null,
			});
			expect(sender.send).toHaveBeenCalledWith({ type: "peer-resumed" });
			// y el relay vuelve a llegar al socket nuevo
			rooms.relay(code, "sender", {
				type: "offer",
				sdp: { type: "offer", sdp: "v=0" },
			});
			expect(newScreen.send).toHaveBeenCalledWith({
				type: "offer",
				sdp: { type: "offer", sdp: "v=0" },
			});
		});

		it("una pantalla sin emparejar que reanuda recibe lo que queda del codigo, no 10 min nuevos", () => {
			const rooms = new RoomService();
			const screen = fakePeer();
			const { code, resumeToken } = rooms.createRoom(screen);
			rooms.connectionLost(code, "screen", screen);
			vi.advanceTimersByTime(30_000);

			const result = rooms.resumeRoom(code, resumeToken, fakePeer());

			expect(result).toMatchObject({ ok: true, role: "screen", paired: false });
			expect(result.ok && result.expiresInMs).toBe(ROOM_TTL_MS - 30_000);
			// y el codigo sigue caducando a sus 10 min originales
			vi.advanceTimersByTime(ROOM_TTL_MS - 30_000 + 1);
			expect(rooms.has(code)).toBe(false);
		});

		it("sin token valido no se reanuda: ni token ajeno, ni el de un emisor anterior, ni sala inexistente", () => {
			const { rooms, sender, code } = pairedRoom();
			rooms.connectionLost(code, "sender", sender);

			expect(rooms.resumeRoom(code, "f".repeat(32), fakePeer())).toEqual({
				ok: false,
				reason: "room-not-found",
			});
			expect(rooms.resumeRoom("ZZZZ", "f".repeat(32), fakePeer())).toEqual({
				ok: false,
				reason: "room-not-found",
			});
		});

		it("durante la ventana el hueco del emisor esta reservado: otro emisor sin token recibe room-full", () => {
			const { rooms, sender, code } = pairedRoom();
			rooms.connectionLost(code, "sender", sender);

			expect(rooms.joinRoom(code, fakePeer())).toEqual({
				ok: false,
				reason: "room-full",
			});
		});

		it("no se une un emisor mientras la pantalla esta en su ventana de gracia", () => {
			const rooms = new RoomService();
			const screen = fakePeer();
			const { code } = rooms.createRoom(screen);
			rooms.connectionLost(code, "screen", screen);

			expect(rooms.joinRoom(code, fakePeer())).toEqual({
				ok: false,
				reason: "room-not-found",
			});
		});

		it("pasada la ventana sin reanudar, la pantalla recibe peer-left y la sala muere", () => {
			const { rooms, onRoomClosed, screen, sender, code } = pairedRoom();
			rooms.connectionLost(code, "sender", sender);

			vi.advanceTimersByTime(PEER_GRACE_TTL_MS + 1);

			expect(rooms.has(code)).toBe(false);
			expect(onRoomClosed).toHaveBeenCalledWith(code);
			expect(onRoomClosed).toHaveBeenCalledTimes(1);
			expect(screen.send).toHaveBeenCalledWith({ type: "peer-left" });
		});

		it("pasada la ventana de la pantalla, el emisor recibe peer-left", () => {
			const { rooms, sender, screen, code } = pairedRoom();
			rooms.connectionLost(code, "screen", screen);

			vi.advanceTimersByTime(PEER_GRACE_TTL_MS + 1);

			expect(rooms.has(code)).toBe(false);
			expect(sender.send).toHaveBeenCalledWith({ type: "peer-left" });
		});

		it("tras caducar la ventana el codigo no sirve a nadie: ni el mismo token, ni join, ni otro emisor", () => {
			const { rooms, sender, code, senderToken } = pairedRoom();
			rooms.connectionLost(code, "sender", sender);
			vi.advanceTimersByTime(PEER_GRACE_TTL_MS + 1);

			expect(rooms.resumeRoom(code, senderToken, fakePeer())).toEqual({
				ok: false,
				reason: "room-not-found",
			});
			expect(rooms.joinRoom(code, fakePeer())).toEqual({
				ok: false,
				reason: "room-not-found",
			});
		});

		it("si los dos lados se pierden, la sala muere en cuanto vence la primera ventana", () => {
			const { rooms, onRoomClosed, sender, screen, code } = pairedRoom();
			rooms.connectionLost(code, "sender", sender);
			vi.advanceTimersByTime(10_000);
			rooms.connectionLost(code, "screen", screen);

			vi.advanceTimersByTime(PEER_GRACE_TTL_MS - 10_000 + 1);

			expect(rooms.has(code)).toBe(false);
			expect(onRoomClosed).toHaveBeenCalledTimes(1);
		});

		it("una salida deliberada (leave) sigue matando la sala al instante, sin ventana", () => {
			const { rooms, screen, sender, code } = pairedRoom();

			rooms.leave(code, "sender", sender);

			expect(rooms.has(code)).toBe(false);
			expect(screen.send).toHaveBeenCalledWith({ type: "peer-left" });
		});

		it("reanudar desplaza al socket viejo: su cierre tardio (leave o corte) no tumba al nuevo", () => {
			const { rooms, onRoomClosed, sender, code, senderToken } = pairedRoom();
			// el server aun no sabia que el socket viejo habia muerto
			const fresh = fakePeer();
			rooms.resumeRoom(code, senderToken, fresh);

			rooms.leave(code, "sender", sender);
			rooms.connectionLost(code, "sender", sender);

			expect(rooms.has(code)).toBe(true);
			expect(onRoomClosed).not.toHaveBeenCalled();
			rooms.relay(code, "screen", { type: "restart-ice" });
			expect(fresh.send).toHaveBeenCalledWith({ type: "restart-ice" });
		});

		it("en cast, el corte del emisor sigue la ruta de pantalla sola (30 min) y reanuda con token recuperando el estado", () => {
			const { rooms, screen, sender, code, senderToken } = pairedRoom();
			rooms.markCasting(code, "movie.mp4");

			rooms.connectionLost(code, "sender", sender);
			vi.advanceTimersByTime(PEER_GRACE_TTL_MS + 1);
			expect(rooms.has(code)).toBe(true); // la ventana de 60 s no aplica

			const result = rooms.resumeRoom(code, senderToken, fakePeer());
			expect(result.ok && result.resumed?.label).toBe("movie.mp4");
			vi.advanceTimersByTime(SCREEN_ALONE_TTL_MS + 1);
			expect(rooms.has(code)).toBe(true);
			expect(screen.send).not.toHaveBeenCalledWith({
				type: "screen-alone-expired",
			});
		});

		it("el token de un emisor anterior deja de valer cuando entra otro en un cast", () => {
			const { rooms, sender, code, senderToken } = pairedRoom();
			rooms.markCasting(code, "movie.mp4");
			rooms.leave(code, "sender", sender);
			rooms.joinRoom(code, fakePeer());

			expect(rooms.resumeRoom(code, senderToken, fakePeer())).toEqual({
				ok: false,
				reason: "room-not-found",
			});
		});
	});
});
