import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { Heartbeat, type HeartbeatSocket } from "./heartbeat.js";

function fakeSocket() {
	let onPong: (() => void) | null = null;
	const socket: HeartbeatSocket & {
		pong: () => void;
		ping: ReturnType<typeof vi.fn>;
		terminate: ReturnType<typeof vi.fn>;
	} = {
		ping: vi.fn(),
		terminate: vi.fn(),
		on: (_event, listener) => {
			onPong = listener;
		},
		pong: () => onPong?.(),
	};
	return socket;
}

describe("Heartbeat", () => {
	beforeEach(() => vi.useFakeTimers());
	afterEach(() => vi.useRealTimers());

	it("manda un ping por tick y no termina a un socket que contesta", () => {
		const hb = new Heartbeat();
		const socket = fakeSocket();
		hb.track(socket);
		hb.start(20_000);

		vi.advanceTimersByTime(20_000);
		expect(socket.ping).toHaveBeenCalledTimes(1);
		socket.pong();
		vi.advanceTimersByTime(20_000);
		socket.pong();
		vi.advanceTimersByTime(20_000);

		expect(socket.ping).toHaveBeenCalledTimes(3);
		expect(socket.terminate).not.toHaveBeenCalled();
		hb.stop();
	});

	it("termina un socket que no contesto al ping del tick anterior", () => {
		const hb = new Heartbeat();
		const dead = fakeSocket();
		const alive = fakeSocket();
		hb.track(dead);
		hb.track(alive);
		hb.start(20_000);

		vi.advanceTimersByTime(20_000);
		alive.pong();
		vi.advanceTimersByTime(20_000);

		expect(dead.terminate).toHaveBeenCalledTimes(1);
		expect(alive.terminate).not.toHaveBeenCalled();
		// Ya fuera del barrido: no se vuelve a terminar ni a pinguear.
		vi.advanceTimersByTime(40_000);
		expect(dead.terminate).toHaveBeenCalledTimes(1);
		hb.stop();
	});

	it("un socket desregistrado deja de pinguearse", () => {
		const hb = new Heartbeat();
		const socket = fakeSocket();
		hb.track(socket);
		hb.untrack(socket);
		hb.sweep();
		expect(socket.ping).not.toHaveBeenCalled();
	});
});
