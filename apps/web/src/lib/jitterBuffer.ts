// Buffer de recepcion de la tele via RTCRtpReceiver.jitterBufferTarget
// ("movie mode", lib/movieMode.ts). No es universal: depende de la
// version de Chromium. Chrome mas antiguo lo llamaba playoutDelayHint
// (en segundos); el Chromium de webOS puede no tener ninguno de los dos
// — que la tele LG lo soporte esta SIN MEDIR (docs/webrtc-quality.md),
// por eso se detecta la funcion y se informa de lo que se logro de
// verdad en vez de suponerlo.
//
// Se aplica a TODOS los receptores (audio y video) con el mismo valor:
// el buffer de cada uno se resuelve por separado y, si solo se agranda
// el de video, el audio llega antes que la imagen.
export type JitterApplyResult = "applied" | "reset" | "unsupported";

type JitterReceiver = RTCRtpReceiver & {
	jitterBufferTarget?: number | null;
	playoutDelayHint?: number | null;
};

export function supportsJitterTarget(): boolean {
	if (typeof RTCRtpReceiver === "undefined") return false;
	return (
		"jitterBufferTarget" in RTCRtpReceiver.prototype ||
		"playoutDelayHint" in RTCRtpReceiver.prototype
	);
}

// ms = 0 devuelve al comportamiento por defecto del navegador (null).
export function applyJitterTarget(
	receivers: readonly RTCRtpReceiver[],
	ms: number,
): JitterApplyResult {
	if (!supportsJitterTarget()) return "unsupported";
	for (const receiver of receivers as readonly JitterReceiver[]) {
		try {
			// `in` sobre el prototipo, no sobre la instancia tipada: TS estrecha
			// a `never` el tipo de la rama que cree imposible.
			if ("jitterBufferTarget" in RTCRtpReceiver.prototype) {
				receiver.jitterBufferTarget = ms > 0 ? ms : null;
			} else {
				receiver.playoutDelayHint = ms > 0 ? ms / 1000 : null;
			}
		} catch (err) {
			// Un valor fuera de rango del navegador lanza RangeError; no debe
			// romper el espejo por un ajuste opcional.
			console.warn("jitter buffer target rejected", err);
		}
	}
	return ms > 0 ? "applied" : "reset";
}
