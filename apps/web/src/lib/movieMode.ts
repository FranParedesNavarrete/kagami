// "Modo pelicula": un preset del emisor para ver cine en la tele, no para
// presentar (el modo escritorio es el de siempre, sin cambios). Todo lo
// que cambia esta aqui, en un solo sitio:
//
//  - contentHint "motion" (en vez de "detail").
//  - techo de bitrate de 8 Mbps como minimo: si el usuario eligio un
//    preset mas alto se respeta; el techo es solo eso, un techo — quien
//    manda es el control de congestion de libwebrtc.
//  - 30 fps como maximo (el cine es 24 fps; mas no aporta).
//  - buffer de jitter de ~400 ms en la tele (JITTER_TARGET_MS), via
//    "set-jitter-target": mas colchon contra los bailes del Wi-Fi a
//    cambio de ~400 ms de latencia, aceptable para ver una pelicula y
//    inaceptable para presentar o jugar.
//
// NO cambia: degradationPreference sigue en "maintain-resolution" en
// todos los modos. Un cambio de resolucion a mitad de stream congela el
// decodificador de la LG (docs/webrtc-quality.md) y es peor que perder
// fps.
export type SenderProfile = "desktop" | "movie";

export const MOVIE_MIN_BITRATE_BPS = 8_000_000;
export const MOVIE_MAX_FRAMERATE = 30;
export const MOVIE_JITTER_TARGET_MS = 400;
// Valor que significa "vuelve al comportamiento por defecto" en
// "set-jitter-target" (SPECS.md §6.1).
export const DEFAULT_JITTER_TARGET_MS = 0;

const STORAGE_KEY = "kagami-profile";

export function loadSenderProfile(): SenderProfile {
	try {
		return localStorage.getItem(STORAGE_KEY) === "movie" ? "movie" : "desktop";
	} catch {
		return "desktop";
	}
}

export function saveSenderProfile(profile: SenderProfile): void {
	try {
		localStorage.setItem(STORAGE_KEY, profile);
	} catch {
		// localStorage puede fallar (modo privado, cuota); no es critico.
	}
}

export interface ProfileSettings {
	contentHint: "detail" | "motion";
	maxBitrate: number;
	maxFramerate: number | null;
	jitterTargetMs: number;
}

// presetBitrate = el techo que eligio el usuario en la fila "calidad";
// userContentHint = lo que eligio en "tipo de contenido" (solo cuenta en
// modo escritorio).
export function profileSettings(
	profile: SenderProfile,
	presetBitrate: number,
	userContentHint: "detail" | "motion",
): ProfileSettings {
	if (profile === "movie") {
		return {
			contentHint: "motion",
			maxBitrate: Math.max(presetBitrate, MOVIE_MIN_BITRATE_BPS),
			maxFramerate: MOVIE_MAX_FRAMERATE,
			jitterTargetMs: MOVIE_JITTER_TARGET_MS,
		};
	}
	return {
		contentHint: userContentHint,
		maxBitrate: presetBitrate,
		maxFramerate: null,
		jitterTargetMs: DEFAULT_JITTER_TARGET_MS,
	};
}
