import { describe, expect, it } from "vitest";
import { sdpSessionId } from "./webrtc.js";

const offer = (id: string, version: number) =>
	`v=0\r\no=- ${id} ${version} IN IP4 127.0.0.1\r\ns=-\r\nt=0 0\r\n`;

describe("sdpSessionId", () => {
	it("la re-oferta del mismo peer connection conserva el id aunque suba la version", () => {
		expect(sdpSessionId(offer("4611731400430051336", 2))).toBe(
			sdpSessionId(offer("4611731400430051336", 3)),
		);
	});

	it("un peer connection nuevo trae otro id", () => {
		expect(sdpSessionId(offer("111", 2))).not.toBe(
			sdpSessionId(offer("222", 2)),
		);
	});

	it("devuelve null si no hay linea o=", () => {
		expect(sdpSessionId("v=0\r\ns=-\r\n")).toBeNull();
	});
});
