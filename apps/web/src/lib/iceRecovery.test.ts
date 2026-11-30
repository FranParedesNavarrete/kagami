import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import {
	DISCONNECTED_GRACE_MS,
	IceRecoveryController,
	MAX_ICE_RESTARTS,
	RESTART_RETRY_MS,
} from "./iceRecovery.js";

function setup() {
	const onRestartIce = vi.fn();
	const onFullRebuild = vi.fn();
	const ctrl = new IceRecoveryController({ onRestartIce, onFullRebuild });
	return { ctrl, onRestartIce, onFullRebuild };
}

describe("IceRecoveryController", () => {
	beforeEach(() => vi.useFakeTimers());
	afterEach(() => vi.useRealTimers());

	it("failed: ICE restart inmediato, nunca reconstruccion", () => {
		const { ctrl, onRestartIce, onFullRebuild } = setup();
		ctrl.onStateChange("connected");
		ctrl.onStateChange("failed");
		expect(onRestartIce).toHaveBeenCalledTimes(1);
		expect(onFullRebuild).not.toHaveBeenCalled();
	});

	it("disconnected que se recupera antes de 3 s no hace nada", () => {
		const { ctrl, onRestartIce } = setup();
		ctrl.onStateChange("connected");
		ctrl.onStateChange("disconnected");
		vi.advanceTimersByTime(DISCONNECTED_GRACE_MS - 100);
		ctrl.onStateChange("connected");
		vi.advanceTimersByTime(60_000);
		expect(onRestartIce).not.toHaveBeenCalled();
	});

	it("disconnected que dura mas de 3 s hace ICE restart", () => {
		const { ctrl, onRestartIce } = setup();
		ctrl.onStateChange("connected");
		ctrl.onStateChange("disconnected");
		vi.advanceTimersByTime(DISCONNECTED_GRACE_MS + 1);
		expect(onRestartIce).toHaveBeenCalledTimes(1);
	});

	it("reintenta cada 10 s mientras no vuelva, y tras MAX restarts cae a reconstruir (una vez)", () => {
		const { ctrl, onRestartIce, onFullRebuild } = setup();
		ctrl.onStateChange("failed");
		for (let i = 1; i < MAX_ICE_RESTARTS; i++) {
			vi.advanceTimersByTime(RESTART_RETRY_MS);
			expect(onRestartIce).toHaveBeenCalledTimes(i + 1);
		}
		expect(onFullRebuild).not.toHaveBeenCalled();
		vi.advanceTimersByTime(RESTART_RETRY_MS);
		expect(onRestartIce).toHaveBeenCalledTimes(MAX_ICE_RESTARTS);
		expect(onFullRebuild).toHaveBeenCalledTimes(1);
		vi.advanceTimersByTime(RESTART_RETRY_MS * 5);
		expect(onFullRebuild).toHaveBeenCalledTimes(1);
	});

	it("al volver a connected se cancelan los reintentos y se reinicia la cuenta", () => {
		const { ctrl, onRestartIce } = setup();
		ctrl.onStateChange("failed");
		ctrl.onStateChange("connected");
		vi.advanceTimersByTime(RESTART_RETRY_MS * 5);
		expect(onRestartIce).toHaveBeenCalledTimes(1);
		ctrl.onStateChange("failed");
		expect(onRestartIce).toHaveBeenCalledTimes(2);
	});

	it("signalingRestored reintenta ya si la conexion sigue mal, y no hace nada si esta bien", () => {
		const { ctrl, onRestartIce } = setup();
		ctrl.onStateChange("connected");
		ctrl.signalingRestored();
		expect(onRestartIce).not.toHaveBeenCalled();
		ctrl.onStateChange("disconnected");
		ctrl.signalingRestored();
		expect(onRestartIce).toHaveBeenCalledTimes(1);
	});

	it("dispose cancela todo", () => {
		const { ctrl, onRestartIce } = setup();
		ctrl.onStateChange("failed");
		ctrl.dispose();
		vi.advanceTimersByTime(RESTART_RETRY_MS * 5);
		expect(onRestartIce).toHaveBeenCalledTimes(1);
	});
});
