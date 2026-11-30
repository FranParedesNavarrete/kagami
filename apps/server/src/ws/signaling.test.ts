import websocketPlugin from "@fastify/websocket";
import { type ServerMessage, ServerMessageSchema } from "@kagami/shared";
import Fastify, { type FastifyInstance } from "fastify";
import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { RoomService } from "../services/roomService.js";
import { registerSignaling } from "./signaling.js";

// Integracion real del handler de WS (cliente WebSocket nativo de Node
// contra un Fastify en un puerto efimero): comprueba el pegamento que los
// tests de RoomService no ven — que un cierre limpio y uno anormal tomen
// caminos distintos y que resume-room funcione de extremo a extremo.

interface Client {
	ws: WebSocket;
	messages: ServerMessage[];
	waitFor(type: ServerMessage["type"]): Promise<ServerMessage>;
	send(message: unknown): void;
}

function connect(port: number): Promise<Client> {
	return new Promise((resolve, reject) => {
		const ws = new WebSocket(`ws://127.0.0.1:${port}/ws`);
		const messages: ServerMessage[] = [];
		const waiters: Array<{
			type: string;
			resolve: (m: ServerMessage) => void;
		}> = [];
		ws.onmessage = (ev) => {
			const msg = ServerMessageSchema.parse(JSON.parse(String(ev.data)));
			messages.push(msg);
			for (const w of [...waiters]) {
				if (w.type === msg.type) {
					waiters.splice(waiters.indexOf(w), 1);
					w.resolve(msg);
				}
			}
		};
		ws.onerror = () => reject(new Error("ws error"));
		ws.onopen = () =>
			resolve({
				ws,
				messages,
				send: (m) => ws.send(JSON.stringify(m)),
				waitFor: (type) => {
					const seen = messages.find((m) => m.type === type);
					if (seen) return Promise.resolve(seen);
					return new Promise((res, rej) => {
						waiters.push({ type, resolve: res });
						setTimeout(() => rej(new Error(`timeout waiting ${type}`)), 3000);
					});
				},
			});
	});
}

describe("signaling WS: cortes y reanudacion (SPECS.md §6.1)", () => {
	let app: FastifyInstance;
	let port: number;
	const open: Client[] = [];

	beforeEach(async () => {
		app = Fastify();
		await app.register(websocketPlugin);
		registerSignaling(app, new RoomService());
		await app.listen({ port: 0, host: "127.0.0.1" });
		port = (app.server.address() as { port: number }).port;
	});

	afterEach(async () => {
		for (const c of open.splice(0)) c.ws.close();
		await app.close();
	});

	async function client() {
		const c = await connect(port);
		open.push(c);
		return c;
	}

	async function pairedRoom() {
		const screen = await client();
		screen.send({ type: "create-room" });
		const created = (await screen.waitFor("room-created")) as Extract<
			ServerMessage,
			{ type: "room-created" }
		>;
		const sender = await client();
		sender.send({ type: "join-room", code: created.code });
		const joined = (await sender.waitFor("room-joined")) as Extract<
			ServerMessage,
			{ type: "room-joined" }
		>;
		await screen.waitFor("peer-joined");
		return { screen, sender, created, joined };
	}

	it("room-created y room-joined traen resumeToken", async () => {
		const { created, joined } = await pairedRoom();
		expect(created.resumeToken).toMatch(/^[0-9a-f]{32}$/);
		expect(joined.resumeToken).toMatch(/^[0-9a-f]{32}$/);
	});

	it("un corte (cierre 3000, no deliberado) deja la sala viva y el emisor la reanuda con su token", async () => {
		const { screen, sender, created, joined } = await pairedRoom();
		sender.ws.close(3000, "network lost");
		const gone = await screen.waitFor("peer-disconnected");
		expect(gone).toMatchObject({ type: "peer-disconnected", graceMs: 60000 });

		const sender2 = await client();
		sender2.send({
			type: "resume-room",
			code: created.code,
			token: joined.resumeToken,
		});
		const resumed = await sender2.waitFor("room-resumed");
		expect(resumed).toMatchObject({
			role: "sender",
			paired: true,
			expiresInMs: null,
		});
		await screen.waitFor("peer-resumed");

		// el relay vuelve a funcionar por el socket nuevo
		sender2.send({ type: "offer", sdp: { type: "offer", sdp: "v=0" } });
		await screen.waitFor("offer");
		expect(screen.messages.some((m) => m.type === "peer-left")).toBe(false);
	});

	it("la pantalla tambien reanuda tras un corte", async () => {
		const { screen, sender, created } = await pairedRoom();
		const token = created.resumeToken as string;
		screen.ws.close(3000, "network lost");
		await sender.waitFor("peer-disconnected");

		const screen2 = await client();
		screen2.send({ type: "resume-room", code: created.code, token });
		await screen2.waitFor("room-resumed");
		await sender.waitFor("peer-resumed");
		sender.send({ type: "ice", candidate: { candidate: "candidate:1" } });
		await screen2.waitFor("ice");
	});

	it("un cierre limpio (1000, como cerrar la pestaña) sigue matando la sala al instante", async () => {
		const { screen, sender } = await pairedRoom();
		sender.ws.close(1000);
		await screen.waitFor("peer-left");
		expect(screen.messages.some((m) => m.type === "peer-disconnected")).toBe(
			false,
		);
	});

	it("un token ajeno no reanuda: error room-not-found, y el hueco del emisor sigue reservado", async () => {
		const { sender, created } = await pairedRoom();
		sender.ws.close(3000);
		await new Promise((r) => setTimeout(r, 50));

		const intruder = await client();
		intruder.send({
			type: "resume-room",
			code: created.code,
			token: "f".repeat(32),
		});
		const err = await intruder.waitFor("error");
		expect(err).toMatchObject({ code: "room-not-found" });

		const intruder2 = await client();
		intruder2.send({ type: "join-room", code: created.code });
		expect(await intruder2.waitFor("error")).toMatchObject({
			code: "room-full",
		});
	});

	it("ping recibe pong", async () => {
		const c = await client();
		c.send({ type: "ping" });
		expect(await c.waitFor("pong")).toEqual({ type: "pong" });
	});

	it("set-jitter-target se relaya del emisor a la pantalla y rechaza valores fuera de rango", async () => {
		const { screen, sender } = await pairedRoom();
		sender.send({ type: "set-jitter-target", ms: 400 });
		expect(await screen.waitFor("set-jitter-target")).toEqual({
			type: "set-jitter-target",
			ms: 400,
		});
		sender.send({ type: "set-jitter-target", ms: 99999 });
		expect(await sender.waitFor("error")).toMatchObject({
			code: "invalid-message",
		});
	});
});
