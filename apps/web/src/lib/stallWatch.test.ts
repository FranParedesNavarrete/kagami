import { describe, expect, it } from "vitest";
import {
	STALL_GIVEUP_MS,
	STALL_MIN_UNDECODED_BYTES,
	STALL_RESTART_MS,
	StallDetector,
} from "./stallWatch.js";

const BIG = STALL_MIN_UNDECODED_BYTES * 4;

describe("StallDetector", () => {
	it("un decodificador que avanza nunca dispara nada", () => {
		const d = new StallDetector();
		for (let i = 0; i < 60; i++) {
			const v = d.update({
				framesDecoded: i * 30,
				bytesReceived: i * BIG,
				nowMs: i * 1000,
			});
			expect(v.action).toBe("none");
		}
	});

	it("pantalla quieta (sin frames y SIN bytes nuevos) no se mata jamas, por mucho que dure", () => {
		const d = new StallDetector();
		d.update({ framesDecoded: 100, bytesReceived: 5_000_000, nowMs: 0 });
		for (let s = 1; s <= 600; s++) {
			const v = d.update({
				framesDecoded: 100,
				bytesReceived: 5_000_000,
				nowMs: s * 1000,
			});
			expect(v.action).toBe("none");
			expect(v.stalledMs).toBe(0);
		}
	});

	it("un goteo residual de bytes (por debajo del umbral) tampoco cuenta como atasco", () => {
		const d = new StallDetector();
		d.update({ framesDecoded: 100, bytesReceived: 0, nowMs: 0 });
		for (let s = 1; s <= 120; s++) {
			const v = d.update({
				framesDecoded: 100,
				bytesReceived: 1_000 + s, // pocos KB en total
				nowMs: s * 1000,
			});
			expect(v.action).toBe("none");
		}
	});

	it("bytes llegando sin frames: restart a los 5 s (una sola vez) y giveup a los 15 s", () => {
		const d = new StallDetector();
		d.update({ framesDecoded: 100, bytesReceived: 0, nowMs: 0 });
		const at = (s: number) =>
			d.update({ framesDecoded: 100, bytesReceived: BIG * s, nowMs: s * 1000 });

		expect(at(1).action).toBe("none"); // arma el cronometro
		expect(at(2).action).toBe("none");
		const restartAt = 1 + STALL_RESTART_MS / 1000 + 1;
		for (let s = 3; s < restartAt; s++) expect(at(s).action).toBe("none");
		expect(at(restartAt).action).toBe("restart");
		expect(at(restartAt + 1).action).toBe("none"); // no repite el restart
		const giveupAt = 1 + STALL_GIVEUP_MS / 1000 + 1;
		for (let s = restartAt + 2; s < giveupAt; s++)
			expect(at(s).action).toBe("none");
		expect(at(giveupAt).action).toBe("giveup");
	});

	it("tras un tramo quieto largo, un atasco real empieza a contar desde que llegan bytes, no desde el ultimo frame", () => {
		const d = new StallDetector();
		d.update({ framesDecoded: 100, bytesReceived: 0, nowMs: 0 });
		// 10 minutos quieto
		d.update({ framesDecoded: 100, bytesReceived: 0, nowMs: 600_000 });
		// llegan bytes y no se decodifican: NO es giveup inmediato
		const v = d.update({
			framesDecoded: 100,
			bytesReceived: BIG,
			nowMs: 601_000,
		});
		expect(v.action).toBe("none");
	});

	it("si vuelven a decodificarse frames, se rearma todo (incluido poder pedir otro restart)", () => {
		const d = new StallDetector();
		d.update({ framesDecoded: 1, bytesReceived: 0, nowMs: 0 });
		d.update({ framesDecoded: 1, bytesReceived: BIG, nowMs: 1_000 });
		expect(
			d.update({ framesDecoded: 1, bytesReceived: BIG * 2, nowMs: 7_000 })
				.action,
		).toBe("restart");
		expect(
			d.update({ framesDecoded: 2, bytesReceived: BIG * 3, nowMs: 8_000 })
				.action,
		).toBe("none");
		d.update({ framesDecoded: 2, bytesReceived: BIG * 4, nowMs: 9_000 });
		expect(
			d.update({ framesDecoded: 2, bytesReceived: BIG * 5, nowMs: 15_000 })
				.action,
		).toBe("restart");
	});
});
