import { afterEach, describe, expect, it, vi } from "vitest";
import {
	MOVIE_JITTER_TARGET_MS,
	MOVIE_MIN_BITRATE_BPS,
	loadSenderProfile,
	profileSettings,
	saveSenderProfile,
} from "./movieMode.js";

describe("profileSettings", () => {
	it("escritorio no cambia nada de lo que ya habia", () => {
		expect(profileSettings("desktop", 5_000_000, "detail")).toEqual({
			contentHint: "detail",
			maxBitrate: 5_000_000,
			maxFramerate: null,
			jitterTargetMs: 0,
		});
		expect(profileSettings("desktop", 2_500_000, "motion").contentHint).toBe(
			"motion",
		);
	});

	it("pelicula: motion, minimo 8 Mbps, 30 fps y 400 ms de buffer", () => {
		expect(profileSettings("movie", 5_000_000, "detail")).toEqual({
			contentHint: "motion",
			maxBitrate: MOVIE_MIN_BITRATE_BPS,
			maxFramerate: 30,
			jitterTargetMs: MOVIE_JITTER_TARGET_MS,
		});
	});

	it("pelicula respeta un preset de bitrate mas alto que el minimo", () => {
		expect(profileSettings("movie", 12_000_000, "detail").maxBitrate).toBe(
			12_000_000,
		);
	});
});

describe("persistencia del perfil", () => {
	afterEach(() => vi.unstubAllGlobals());

	function stubStorage() {
		const store = new Map<string, string>();
		vi.stubGlobal("localStorage", {
			getItem: (k: string) => store.get(k) ?? null,
			setItem: (k: string, v: string) => void store.set(k, v),
		});
	}

	it("por defecto es escritorio y recuerda pelicula", () => {
		stubStorage();
		expect(loadSenderProfile()).toBe("desktop");
		saveSenderProfile("movie");
		expect(loadSenderProfile()).toBe("movie");
		saveSenderProfile("desktop");
		expect(loadSenderProfile()).toBe("desktop");
	});

	it("si localStorage lanza, cae a escritorio sin romper", () => {
		vi.stubGlobal("localStorage", {
			getItem: () => {
				throw new Error("blocked");
			},
			setItem: () => {
				throw new Error("blocked");
			},
		});
		expect(loadSenderProfile()).toBe("desktop");
		expect(() => saveSenderProfile("movie")).not.toThrow();
	});
});
