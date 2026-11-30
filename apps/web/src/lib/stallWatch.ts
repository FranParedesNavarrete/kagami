// Detector de "decodificador atascado" de la vista pantalla.
//
// Lo que se quiere cazar: la LG se congelo al cambiar de resolucion a
// mitad de stream (docs/webrtc-quality.md) — el video SIGUE LLEGANDO
// pero la tele deja de decodificarlo. La firma de eso es "llegan bytes
// de video que no se convierten en frames" (framesDecoded quieto con
// bytesReceived creciendo).
//
// Lo que NO se debe cazar: una captura de pantalla solo produce frames
// cuando el contenido cambia, asi que una pelicula en pausa o un
// escritorio quieto pueden dejar framesDecoded parado sin que nada falle.
// Cuando el emisor no manda nada tampoco llegan bytes. La version
// anterior solo miraba framesDecoded y, con la pantalla quieta, pedia un
// restart a los 5 s y mataba la sala a los 15 s. Sobre si Chrome repite
// frames de pantalla quieta (zero-hertz screenshare, ~1 fps) no hay forma
// de afirmarlo desde aqui para cada version de Chrome/Mac: no se depende
// de ello — con o sin repeticion, "sin bytes nuevos" nunca cuenta como
// atasco.
export const STALL_RESTART_MS = 5_000;
export const STALL_GIVEUP_MS = 15_000;
// Bytes de video sin decodificar a partir de los cuales se considera que
// el flujo "esta llegando de verdad". A 5 Mbps son ~80 ms de video; un
// goteo residual (un keyframe suelto por un PLI) no basta para armarlo.
export const STALL_MIN_UNDECODED_BYTES = 64 * 1024;

export type StallAction = "none" | "restart" | "giveup";

export interface StallSample {
	framesDecoded: number;
	bytesReceived: number;
	nowMs: number;
}

export interface StallVerdict {
	action: StallAction;
	// Tiempo con bytes llegando sin decodificarse (0 si no hay atasco).
	stalledMs: number;
}

export class StallDetector {
	private lastFrames: number | null = null;
	private bytesAtLastDecode = 0;
	private stallStartedAt: number | null = null;
	private restarted = false;

	update(sample: StallSample): StallVerdict {
		if (this.lastFrames === null || sample.framesDecoded !== this.lastFrames) {
			this.lastFrames = sample.framesDecoded;
			this.bytesAtLastDecode = sample.bytesReceived;
			this.stallStartedAt = null;
			this.restarted = false;
			return { action: "none", stalledMs: 0 };
		}

		const undecoded = sample.bytesReceived - this.bytesAtLastDecode;
		if (undecoded < STALL_MIN_UNDECODED_BYTES) {
			// Fuente quieta (o goteo): no hay nada que decodificar, no hay
			// atasco. Se descarta cualquier armado a medias.
			this.stallStartedAt = null;
			return { action: "none", stalledMs: 0 };
		}

		if (this.stallStartedAt === null) this.stallStartedAt = sample.nowMs;
		const stalledMs = sample.nowMs - this.stallStartedAt;
		if (stalledMs > STALL_GIVEUP_MS) return { action: "giveup", stalledMs };
		if (stalledMs > STALL_RESTART_MS && !this.restarted) {
			this.restarted = true;
			return { action: "restart", stalledMs };
		}
		return { action: "none", stalledMs };
	}
}
