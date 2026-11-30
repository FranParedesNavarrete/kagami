import { JITTER_TARGET_MAX_MS } from "@kagami/shared";
import { CircleAlert, Maximize } from "lucide-react";
import { useCallback, useEffect, useRef, useState } from "react";
import { DebugOverlay } from "../../components/DebugOverlay.js";
import { Lockup } from "../../components/Lockup.js";
import { QrCode } from "../../components/QrCode.js";
import { useSignaling } from "../../hooks/useSignaling.js";
import { type I18nKey, useI18n } from "../../i18n/i18n.js";
import {
	type AspectMode,
	containerStyleForAspect,
	videoObjectFitForAspect,
} from "../../lib/aspect.js";
import {
	AutoHideController,
	FULLSCREEN_BUTTON_HIDE_MS,
} from "../../lib/autoHideControls.js";
import { formatTime } from "../../lib/format.js";
import { enterFullscreen } from "../../lib/fullscreen.js";
import {
	type JitterApplyResult,
	applyJitterTarget,
} from "../../lib/jitterBuffer.js";
import { type MediaErrorKind, mediaErrorKind } from "../../lib/mediaError.js";
import { StallDetector } from "../../lib/stallWatch.js";
import {
	type PeerSession,
	RTC_CONFIG,
	createPeerSession,
	iceCandidateToMessage,
	sdpSessionId,
} from "../../lib/webrtc.js";
import { getInboundVideoStats } from "../../lib/webrtcStats.js";

function mediaErrorKey(kind: MediaErrorKind): I18nKey {
	return `mediaError.${kind}` as I18nKey;
}

const DEBUG = new URLSearchParams(location.search).get("debug") === "1";

// Dos redes de seguridad distintas, no confundirlas:
//
//  - Decodificador atascado (lib/stallWatch.ts): la tele real se congelo
//    justo al pasar de resolucion baja a alta a mitad de stream (ver
//    docs/webrtc-quality.md) — llegan bytes y no salen frames. Pide un
//    "restart-ice" al emisor, que es la RECONSTRUCCION completa del peer
//    connection (reinicia la cadena de decodificacion de la tele), y si
//    tampoco basta, se rinde. LIMITACION CONOCIDA, sin verificar contra un
//    cuelgue real: si lo atascado es el decodificador y no la red,
//    reconstruir el peer connection puede no arreglar nada; lo unico
//    garantizado es que el giveup saca de la imagen congelada.
//
//  - Red caida (connectionState "disconnected"/"failed"): NO se pide
//    reconstruccion. El emisor es quien ofrece y quien hace el ICE restart
//    real sobre el MISMO peer connection (SenderView + lib/iceRecovery.ts);
//    aqui se acepta esa re-oferta sobre la conexion existente (case
//    "offer"), se avisa en pantalla pasados NET_TROUBLE_MS y solo se
//    abandona la sala si pasan NET_GIVEUP_MS sin recuperarse — la misma
//    ventana de gracia que el server da a la señalizacion.
const NET_TROUBLE_MS = 3_000;
const NET_GIVEUP_MS = 60_000;

type ScreenState =
	| { phase: "connecting" }
	| { phase: "code"; code: string; expiresInMs: number }
	| { phase: "peer-connecting" }
	| { phase: "sharing" }
	| {
			phase: "casting";
			url: string;
			needsInteraction: boolean;
			errorKind: MediaErrorKind | null;
	  }
	| { phase: "stalled" }
	| { phase: "error"; message: string };

function senderUrl(code: string): string {
	return `${location.origin}/?code=${code}`;
}

// Vista de la tele: HTTP plano, sin APIs de contexto seguro (SPECS.md §4.4).
export function ScreenView() {
	const { status, send, subscribe } = useSignaling();
	const { t } = useI18n();
	const [netTrouble, setNetTrouble] = useState(false);
	const [state, setState] = useState<ScreenState>({ phase: "connecting" });
	const [debugInfo, setDebugInfo] = useState<Record<string, string>>({});
	const [aspectMode, setAspectMode] = useState<AspectMode>("auto");
	const videoRef = useRef<HTMLVideoElement>(null);
	const castVideoRef = useRef<HTMLVideoElement>(null);
	const sessionRef = useRef<PeerSession | null>(null);
	const statsIntervalRef = useRef<number | null>(null);
	const wakeLockRef = useRef<WakeLockSentinel | null>(null);
	// Id de sesion SDP del emisor al que esta atado el peer connection
	// actual (ver sdpSessionId): decide si una oferta es re-oferta o nueva.
	const remoteSdpIdRef = useRef<string | null>(null);
	const netTroubleTimerRef = useRef<number | null>(null);
	const netGiveUpTimerRef = useRef<number | null>(null);
	// El emisor manda el buffer de jitter que quiere ("movie mode") antes
	// que la oferta, asi que el peer connection puede no existir todavia:
	// se guarda aqui y se aplica cuando haya receptores.
	const jitterTargetRef = useRef(0);
	const [jitterResult, setJitterResult] = useState<JitterApplyResult | null>(
		null,
	);
	// La sala se pide al abrir el socket por primera vez y otra vez solo
	// cuando se pierde de verdad (resume-failed): reconectar y reanudar no
	// debe pedir un codigo nuevo.
	const needsRoomRef = useRef(true);
	// El switch de mensajes WS vive en un efecto que no se re-suscribe en
	// cada render (deps abajo) — leer `state.phase` ahi dentro daria un
	// valor obsoleto. Un ref se actualiza sin re-suscribir nada, igual que
	// ya hace `streamRef`/`sessionRef` en el resto de esta vista.
	const phaseRef = useRef<ScreenState["phase"]>("connecting");
	useEffect(() => {
		phaseRef.current = state.phase;
	}, [state.phase]);

	// Cuenta atras real de la caducidad del codigo (encargo de rediseño,
	// parte 13): "Expires in 10 min" mentia en cuanto pasaba un minuto,
	// porque expiresInMs solo se leia una vez al recibir el mensaje. Aqui
	// se recalcula cada segundo a partir de un timestamp real, nunca del
	// valor original sin mas.
	const codeStartedAtRef = useRef(0);
	const [nowTick, setNowTick] = useState(0);
	useEffect(() => {
		if (state.phase !== "code") return;
		const interval = window.setInterval(() => setNowTick((n) => n + 1), 1000);
		return () => clearInterval(interval);
	}, [state.phase]);
	const remainingMs =
		state.phase === "code"
			? Math.max(
					0,
					state.expiresInMs - (performance.now() - codeStartedAtRef.current),
				)
			: 0;
	// nowTick solo existe para forzar el recalculo de arriba cada segundo.
	void nowTick;

	// Intento de autoplay explicito (no el atributo HTML) para poder
	// capturar el rechazo: si la tele exige interaccion, se pide con letra
	// enorme en vez de quedarse en negro (encargo M1, parte 2). M-1 midio
	// que el autoplay sin interaccion SI funciona en esta LG — esto es la
	// red de seguridad para cuando no sea el caso (otra tele, otro navegador).
	const castUrl = state.phase === "casting" ? state.url : null;
	useEffect(() => {
		if (castUrl === null) return;
		const video = castVideoRef.current;
		if (!video) return;
		video.play().catch(() => {
			setState((prev) =>
				prev.phase === "casting" ? { ...prev, needsInteraction: true } : prev,
			);
		});
	}, [castUrl]);

	useEffect(() => {
		if (status === "open" && needsRoomRef.current) {
			needsRoomRef.current = false;
			send({ type: "create-room" });
		}
	}, [status, send]);

	// Cero scroll, siempre, en cualquier modo y tambien en la pantalla de
	// codigo — toggle de clase (ver index.css), nunca calculo de estilos
	// por JS. Se quita al desmontar para no afectar a otras vistas (el
	// emisor si necesita poder hacer scroll en pantallas pequeñas).
	useEffect(() => {
		document.documentElement.classList.add("kagami-fullscreen");
		document.body.classList.add("kagami-fullscreen");
		return () => {
			document.documentElement.classList.remove("kagami-fullscreen");
			document.body.classList.remove("kagami-fullscreen");
		};
	}, []);

	// La tele se duerme sola: el salvapantallas de webOS no considera un
	// video WebRTC "actividad". Screen Wake Lock API mientras hay video;
	// si el navegador no la soporta (posible en webOS), no hay fallback
	// por JS — hay que desactivar el salvapantallas en la propia tele
	// (no es el modo eco). Ver docs/webrtc-quality.md.
	useEffect(() => {
		const active = state.phase === "sharing" || state.phase === "casting";
		if (!active || !("wakeLock" in navigator)) return;
		let cancelled = false;
		navigator.wakeLock
			.request("screen")
			.then((lock) => {
				if (cancelled) {
					lock.release().catch(() => {});
					return;
				}
				wakeLockRef.current = lock;
			})
			.catch((err) => console.warn("wake lock request failed", err));
		return () => {
			cancelled = true;
			wakeLockRef.current?.release().catch(() => {});
			wakeLockRef.current = null;
		};
	}, [state.phase]);

	// Boton de pantalla completa (encargo M1, parte F) — el elemento de
	// video correcto depende de la fase (espejo o cast), pero el nodo raiz
	// a pedir en pantalla completa es siempre el mismo (ver fullscreen.ts).
	const handleFullscreenClick = useCallback(() => {
		const video =
			state.phase === "casting"
				? castVideoRef.current
				: state.phase === "sharing"
					? videoRef.current
					: null;
		enterFullscreen(document.documentElement, video);
	}, [state.phase]);

	// Controles con el mismo comportamiento que cualquier reproductor de
	// video (encargo de cierre de kagami, parte 2): visibles al entrar,
	// se esconden solos a los 5s sin interaccion. Toque, movimiento de
	// raton Y pulsacion de tecla cuentan como actividad — esto ultimo es
	// lo importante, porque el mando de webOS manda eventos de teclado,
	// no toques ni clics; escuchar solo click/touchstart dejaria el boton
	// irrecuperable desde el sofa. La logica de cuando esconder vive en
	// autoHideControls.ts (probada con temporizadores falsos); aqui solo
	// se conecta a los listeners reales. Activo desde el primer momento
	// (encargo de rediseño, parte 14 — el lockup y el boton son un fijo
	// de toda la vista pantalla, no solo mientras hay video).
	const [controlsVisible, setControlsVisible] = useState(true);
	const autoHideControllerRef = useRef<AutoHideController | null>(null);
	useEffect(() => {
		const controller = new AutoHideController({
			hideAfterMs: FULLSCREEN_BUTTON_HIDE_MS,
			onVisibilityChange: setControlsVisible,
		});
		autoHideControllerRef.current = controller;
		const noteActivity = () => controller.noteActivity();
		window.addEventListener("mousemove", noteActivity);
		window.addEventListener("touchstart", noteActivity);
		window.addEventListener("keydown", noteActivity);
		return () => {
			controller.dispose();
			autoHideControllerRef.current = null;
			window.removeEventListener("mousemove", noteActivity);
			window.removeEventListener("touchstart", noteActivity);
			window.removeEventListener("keydown", noteActivity);
		};
	}, []);

	const stopStatsWatcher = useCallback(() => {
		if (statsIntervalRef.current !== null) {
			clearInterval(statsIntervalRef.current);
			statsIntervalRef.current = null;
		}
	}, []);

	// El error, una vez ocurre, sigue activo hasta el proximo cast-url —
	// no hasta el proximo evento del <video> (timeupdate/pause siguen
	// disparandose despues de un error y mandaban errorMessage:null,
	// borrando el aviso en el emisor un instante despues de mostrarlo).
	const castErrorRef = useRef<MediaErrorKind | null>(null);

	// Refleja el estado real del <video> de cast en el emisor (posicion,
	// duracion, pausado, terminado, error) — el emisor no tiene forma
	// propia de saberlo, el video vive solo en la tele.
	const reportCastStatus = useCallback(() => {
		const video = castVideoRef.current;
		if (!video) return;
		send({
			type: "cast-status",
			currentTimeSec: video.currentTime,
			durationSec: Number.isFinite(video.duration) ? video.duration : null,
			paused: video.paused,
			ended: video.ended,
			// El server guarda el ultimo cast-status para poder devolverselo
			// al emisor si reconecta tras bloquear el telefono (SPECS.md §6)
			// — sin esto, un reconectado veria el volumen a un valor
			// inventado en vez del real de la tele.
			volume: video.volume,
			errorMessage: castErrorRef.current,
		});
	}, [send]);

	const clearNetWatch = useCallback(() => {
		if (netTroubleTimerRef.current !== null)
			clearTimeout(netTroubleTimerRef.current);
		if (netGiveUpTimerRef.current !== null)
			clearTimeout(netGiveUpTimerRef.current);
		netTroubleTimerRef.current = null;
		netGiveUpTimerRef.current = null;
		setNetTrouble(false);
	}, []);

	// Cierra el peer connection de espejo y todo lo que cuelga de el.
	const closePeer = useCallback(() => {
		stopStatsWatcher();
		clearNetWatch();
		sessionRef.current?.pc.close();
		sessionRef.current = null;
		remoteSdpIdRef.current = null;
		if (videoRef.current) videoRef.current.srcObject = null;
	}, [stopStatsWatcher, clearNetWatch]);

	// Abandona un espejo irrecuperable y vuelve a un codigo nuevo en vez de
	// dejar una imagen congelada para siempre.
	const giveUpMirror = useCallback(() => {
		send({ type: "leave" });
		closePeer();
		setState({ phase: "stalled" });
		window.setTimeout(() => send({ type: "create-room" }), 2_500);
	}, [send, closePeer]);

	const applyJitter = useCallback((pc: RTCPeerConnection) => {
		setJitterResult(
			applyJitterTarget(pc.getReceivers(), jitterTargetRef.current),
		);
	}, []);

	// Vigila el decodificador cada segundo (lib/stallWatch.ts): bytes que
	// llegan sin convertirse en frames. Una fuente quieta (pelicula en
	// pausa) no manda bytes y no es un atasco. Si la conexion sigue
	// "connected" y hay atasco, pide el restart-ice (reconstruccion) al
	// emisor; si eso tampoco lo saca, se rinde.
	const watchStats = useCallback(
		(pc: RTCPeerConnection) => {
			stopStatsWatcher();
			const detector = new StallDetector();

			statsIntervalRef.current = window.setInterval(async () => {
				const inbound = await getInboundVideoStats(pc);
				if (!inbound) return;
				const alive = pc.connectionState === "connected";
				const { action, stalledMs } = detector.update({
					framesDecoded: inbound.framesDecoded,
					bytesReceived: inbound.bytesReceived,
					nowMs: performance.now(),
				});

				if (DEBUG) {
					setDebugInfo({
						"ice state": pc.iceConnectionState,
						"conn state": pc.connectionState,
						"frames decoded": String(inbound.framesDecoded),
						"frames dropped": String(inbound.framesDropped),
						"bytes received": String(inbound.bytesReceived),
						resolution:
							inbound.frameWidth && inbound.frameHeight
								? `${inbound.frameWidth}x${inbound.frameHeight}`
								: "?",
						"decoder stalled for": `${Math.round(stalledMs / 1000)}s`,
						"jitter target": `${jitterTargetRef.current} ms`,
					});
				}

				if (!alive) return;
				if (action === "giveup") {
					giveUpMirror();
				} else if (action === "restart") {
					send({ type: "restart-ice" });
				}
			}, 1_000);
		},
		[send, stopStatsWatcher, giveUpMirror],
	);

	// Conexion nueva (primera oferta, o el emisor reconstruyo su peer
	// connection por completo).
	const acceptOfferOnNewPeer = useCallback(
		(sdp: RTCSessionDescriptionInit) => {
			closePeer();
			const pc = new RTCPeerConnection(RTC_CONFIG);
			const session = createPeerSession(pc);
			sessionRef.current = session;
			remoteSdpIdRef.current = sdp.sdp ? sdpSessionId(sdp.sdp) : null;

			pc.ontrack = (ev) => {
				const video = videoRef.current;
				if (video) {
					video.srcObject = ev.streams[0] ?? new MediaStream([ev.track]);
					video.play().catch(() => {});
				}
				if (jitterTargetRef.current > 0) applyJitter(pc);
				setState({ phase: "sharing" });
				watchStats(pc);
			};
			pc.onicecandidate = (ev) => {
				if (ev.candidate)
					send({
						type: "ice",
						candidate: iceCandidateToMessage(ev.candidate),
					});
			};
			pc.onconnectionstatechange = () => {
				if (sessionRef.current?.pc !== pc) return;
				const st = pc.connectionState;
				if (st === "connected") {
					clearNetWatch();
				} else if (st === "disconnected" || st === "failed") {
					if (netTroubleTimerRef.current === null)
						netTroubleTimerRef.current = window.setTimeout(
							() => setNetTrouble(true),
							NET_TROUBLE_MS,
						);
					if (netGiveUpTimerRef.current === null)
						netGiveUpTimerRef.current = window.setTimeout(
							giveUpMirror,
							NET_GIVEUP_MS,
						);
				}
			};

			session
				.setRemoteDescription(sdp)
				.then(() => pc.createAnswer())
				.then(async (answer) => {
					await pc.setLocalDescription(answer);
					send({
						type: "answer",
						sdp: answer as { type: "answer"; sdp: string },
					});
				})
				.catch((err) => setState({ phase: "error", message: String(err) }));
		},
		[closePeer, clearNetWatch, giveUpMirror, send, watchStats, applyJitter],
	);

	// Re-oferta del MISMO emisor (ICE restart tras un corte de red): se
	// aplica sobre el peer connection que ya esta decodificando, sin tocar
	// el <video> ni el decodificador. Si algo falla, se cae a montar una
	// conexion nueva con esa misma oferta.
	const handleOffer = useCallback(
		(sdp: RTCSessionDescriptionInit) => {
			const existing = sessionRef.current;
			const sameSession =
				existing !== null &&
				existing.pc.signalingState !== "closed" &&
				sdp.sdp !== undefined &&
				remoteSdpIdRef.current !== null &&
				sdpSessionId(sdp.sdp) === remoteSdpIdRef.current;
			if (!existing || !sameSession) {
				acceptOfferOnNewPeer(sdp);
				return;
			}
			const pc = existing.pc;
			existing
				.setRemoteDescription(sdp)
				.then(() => pc.createAnswer())
				.then(async (answer) => {
					await pc.setLocalDescription(answer);
					send({
						type: "answer",
						sdp: answer as { type: "answer"; sdp: string },
					});
				})
				.catch((err) => {
					console.warn("re-offer failed, rebuilding peer connection", err);
					acceptOfferOnNewPeer(sdp);
				});
		},
		[acceptOfferOnNewPeer, send],
	);

	useEffect(
		() =>
			subscribe((msg) => {
				switch (msg.type) {
					case "room-created":
						codeStartedAtRef.current = performance.now();
						setState({
							phase: "code",
							code: msg.code,
							expiresInMs: msg.expiresInMs,
						});
						break;

					case "peer-joined":
						// Puede ser el emparejamiento inicial (pasar a esperar una
						// oferta o un cast), o un emisor reconectando a una sala que
						// quedo "pantalla sola" durante un cast (SPECS.md §6) — en ese
						// caso NO hay que tocar el estado: el video ya esta
						// reproduciendose y no depende de que el emisor este ahi.
						if (phaseRef.current !== "casting") {
							setState({ phase: "peer-connecting" });
						}
						break;

					case "offer":
						handleOffer(msg.sdp);
						break;

					case "ice":
						sessionRef.current?.addRemoteIce(msg.candidate);
						break;

					case "set-aspect-mode":
						setAspectMode(msg.mode);
						break;

					case "cast-url":
						// Un cast puede llegar en cualquier estado previo (recien
						// emparejado, o cambiando de espejo a cast en la misma sala) —
						// se cierra cualquier PeerConnection de espejo que hubiera.
						closePeer();
						castErrorRef.current = null;
						setState({
							phase: "casting",
							url: msg.url,
							needsInteraction: false,
							errorKind: null,
						});
						break;

					case "cast-file-ready":
						// Igual que "cast-url", pero el path es relativo: el emisor
						// pudo subir por un host distinto (HTTPS, detras de un
						// dominio), la pantalla siempre resuelve contra su propio
						// origen (SPECS.md §4.4 — HTTP plano, mismo server real).
						closePeer();
						castErrorRef.current = null;
						setState({
							phase: "casting",
							url: new URL(msg.path, location.origin).toString(),
							needsInteraction: false,
							errorKind: null,
						});
						break;

					case "cast-play":
						castVideoRef.current?.play().catch(() => {
							setState((prev) =>
								prev.phase === "casting"
									? { ...prev, needsInteraction: true }
									: prev,
							);
						});
						break;

					case "cast-pause":
						castVideoRef.current?.pause();
						break;

					case "cast-seek":
						if (castVideoRef.current)
							castVideoRef.current.currentTime = msg.positionSec;
						break;

					case "cast-volume":
						if (castVideoRef.current)
							castVideoRef.current.volume = Math.min(
								1,
								Math.max(0, msg.volume),
							);
						break;

					case "peer-left":
						// Es justo la ventaja del cast frente al espejo (SPECS.md §2 y
						// §6): el emisor puede desconectarse (bloquear el telefono) sin
						// que el video se detenga — vive solo en el <video> de la tele,
						// no depende de que el WS del emisor siga vivo. La sala queda
						// "pantalla sola" en el server (hasta 30 min, SPECS.md §6): el
						// MISMO codigo puede reconectar y recuperar el control. Si nadie
						// lo hace a tiempo, llega "screen-alone-expired" aparte — eso si
						// hay que atenderlo.
						if (phaseRef.current === "casting") break;
						closePeer();
						setState({ phase: "connecting" });
						send({ type: "create-room" });
						break;

					case "screen-alone-expired":
						// Se acabaron los 30 min de "pantalla sola" sin que nadie
						// reconectara — esta vez la sala si murio de verdad, a
						// diferencia de "peer-left" durante el cast (que se ignora
						// arriba a proposito).
						closePeer();
						if (castVideoRef.current) castVideoRef.current.src = "";
						castErrorRef.current = null;
						setState({ phase: "connecting" });
						send({ type: "create-room" });
						break;

					case "set-jitter-target": {
						jitterTargetRef.current = Math.min(JITTER_TARGET_MAX_MS, msg.ms);
						const pc = sessionRef.current?.pc;
						if (pc) applyJitter(pc);
						break;
					}

					case "resume-failed":
						// La señalizacion no pudo reanudar la sala (el server ya no
						// la tiene, o no se logro volver dentro de su ventana). Igual
						// que cuando muere la sala: a un codigo nuevo.
						closePeer();
						if (castVideoRef.current) castVideoRef.current.src = "";
						castErrorRef.current = null;
						needsRoomRef.current = true;
						setState({ phase: "connecting" });
						break;

					// "room-resumed", "peer-disconnected" y "peer-resumed" no piden
					// nada a la pantalla: el estado (codigo en pantalla, video,
					// cast) vive aqui, no en el server, y el ICE restart lo inicia
					// el emisor al enterarse (peer-resumed).

					case "error":
						setState({ phase: "error", message: msg.message });
						break;
				}
			}),
		[subscribe, send, closePeer, handleOffer, applyJitter],
	);

	useEffect(
		() => () => {
			stopStatsWatcher();
			clearNetWatch();
		},
		[stopStatsWatcher, clearNetWatch],
	);

	return (
		<div
			className="relative flex h-[100dvh] w-[100dvw] items-center justify-center overflow-hidden bg-ink text-silver"
			style={!controlsVisible ? { cursor: "none" } : undefined}
		>
			{/* La caja decide el tamaño por modo (containerStyleForAspect); el
			    video en si es siempre 100%/100%/block dentro de ella y solo
			    cambia su object-fit (videoObjectFitForAspect). Lo que se ve
			    "vacio" alrededor de la caja es el fondo de este div raiz
			    asomando — nunca un elemento de franja por encima del video. */}
			<div
				data-testid="video-wrapper"
				className={
					state.phase === "sharing"
						? "flex items-center justify-center"
						: "hidden"
				}
				style={
					state.phase === "sharing"
						? containerStyleForAspect(aspectMode)
						: undefined
				}
			>
				{/* biome-ignore lint/a11y/useMediaCaption: espejo en vivo, no hay pista de subtitulos que adjuntar */}
				<video
					ref={videoRef}
					autoPlay
					playsInline
					className="block h-full w-full"
					style={{ objectFit: videoObjectFitForAspect(aspectMode) }}
				/>
			</div>

			{state.phase === "casting" && (
				<div className="relative flex h-full w-full items-center justify-center">
					{/* biome-ignore lint/a11y/useMediaCaption: cast de un video externo del emisor, sin pista de subtitulos que adjuntar */}
					<video
						ref={castVideoRef}
						data-testid="cast-video"
						src={state.url}
						playsInline
						className="h-full w-full"
						style={{ objectFit: "contain" }}
						onLoadedMetadata={() => reportCastStatus()}
						onTimeUpdate={() => reportCastStatus()}
						onPlay={() => {
							setState((prev) =>
								prev.phase === "casting"
									? { ...prev, needsInteraction: false }
									: prev,
							);
							reportCastStatus();
						}}
						onPause={() => reportCastStatus()}
						onEnded={() => reportCastStatus()}
						onError={(ev) => {
							const kind = mediaErrorKind(ev.currentTarget.error);
							castErrorRef.current = kind;
							setState((prev) =>
								prev.phase === "casting" ? { ...prev, errorKind: kind } : prev,
							);
							reportCastStatus();
						}}
					/>
					{state.needsInteraction && !state.errorKind && (
						<div className="absolute inset-0 flex flex-col items-center justify-center gap-6 bg-ink/80 text-center">
							<p className="text-4xl">{t("screen.castTapToPlay")}</p>
							<button
								type="button"
								onClick={() => {
									castVideoRef.current
										?.play()
										.then(() => {
											setState((prev) =>
												prev.phase === "casting"
													? { ...prev, needsInteraction: false }
													: prev,
											);
										})
										.catch(() => {});
								}}
								className="cursor-pointer rounded-md bg-silver px-10 py-5 text-3xl font-semibold text-ink hover:bg-white"
							>
								{t("screen.castTapToPlayButton")}
							</button>
						</div>
					)}
					{state.errorKind && (
						<div className="absolute inset-0 flex items-center justify-center bg-ink/90 px-[6%] text-center">
							<div className="flex max-w-[66%] flex-col items-center gap-[0.5em]">
								<CircleAlert
									size={34}
									strokeWidth={1.5}
									className="mb-[2%] text-coral"
								/>
								<h3 className="text-[clamp(17px,2.6vw,34px)] font-semibold text-coral">
									{t("screen.castErrorTitle")}
								</h3>
								<p className="text-[clamp(11px,1.5vw,18px)] text-muted">
									{t(mediaErrorKey(state.errorKind))}
									<br />
									{t("screen.castErrorHint")}
								</p>
							</div>
						</div>
					)}
				</div>
			)}

			{state.phase !== "sharing" && state.phase !== "casting" && (
				<div className="flex flex-col items-center gap-6 text-center">
					{state.phase === "connecting" && (
						<p className="text-4xl text-muted">{t("screen.connecting")}</p>
					)}

					{state.phase === "code" && (
						<>
							<div data-testid="room-code" className="mb-[3%]">
								{/* inline-block + margin, nunca flex/grid: un contenedor flex
								hace que innerText() inserte un salto de linea entre cada
								celda (cada hijo de flex se trata como "de bloque" a
								efectos de serializar texto, aunque se vean en fila) — el
								propio e2e lee el codigo con innerText() y se rompia. */}
								{state.code.split("").map((char, i) => (
									<span
										// biome-ignore lint/suspicious/noArrayIndexKey: el codigo es estable mientras esta fase esta montada
										key={i}
										className="mr-[clamp(6px,1.1vw,16px)] inline-block min-w-[0.72em] border-b-[3px] border-glass-dim px-[0.12em] pt-[0.06em] pb-[0.1em] font-display text-[clamp(44px,9.5vw,132px)] font-semibold leading-none text-silver last:mr-0"
									>
										{char}
									</span>
								))}
							</div>
							<div
								className="inline-block w-[clamp(96px,22vw,300px)] overflow-hidden rounded-lg bg-silver leading-none"
								data-testid="room-code-qr"
							>
								<QrCode value={senderUrl(state.code)} />
							</div>
							<p className="mt-[3%] text-[clamp(11px,1.5vw,19px)] text-muted">
								{t("screen.waitingHint")}
							</p>
							<div
								className="mt-[2.4%] flex items-center justify-center gap-2.5"
								aria-label={t("screen.expiresInAria")}
							>
								<div className="h-[3px] w-[clamp(90px,14vw,190px)] overflow-hidden rounded-full bg-ink-4">
									<div
										className="h-full rounded-full bg-glass transition-[width] duration-1000 ease-linear"
										style={{
											width: `${Math.min(100, Math.max(0, (remainingMs / state.expiresInMs) * 100))}%`,
										}}
									/>
								</div>
								<span className="font-mono text-[clamp(9px,1.1vw,13px)] text-faint">
									{formatTime(remainingMs / 1000)}
								</span>
							</div>
						</>
					)}

					{state.phase === "peer-connecting" && (
						<p className="text-4xl text-muted">{t("screen.peerConnecting")}</p>
					)}

					{state.phase === "stalled" && (
						<p className="text-4xl text-amber">{t("screen.stalled")}</p>
					)}

					{state.phase === "error" && (
						<p className="text-3xl text-coral">
							{t("screen.errorPrefix", { message: state.message })}
						</p>
					)}
				</div>
			)}

			{/* Marca y boton de pantalla completa: siempre fuera de la caja del
			    video (video-wrapper) — encargo de rediseño, regla que no se
			    puede romper. Son un fijo de toda la vista pantalla, no solo
			    mientras hay video (encargo, parte 14). */}
			<div className="absolute left-[3.5%] top-[3.5%] opacity-50">
				<Lockup size={20} />
			</div>
			<button
				type="button"
				data-testid="fullscreen-button"
				onClick={handleFullscreenClick}
				onFocus={() => autoHideControllerRef.current?.setFocused(true)}
				onBlur={() => autoHideControllerRef.current?.setFocused(false)}
				aria-label={t("screen.fullscreen")}
				title={t("screen.fullscreen")}
				// opacity + pointer-events, nunca desmontar ni display:none: la
				// caja no cambia de tamaño (cero scroll en ningun estado) y el
				// boton sigue alcanzable por tabulacion con el mando aunque este
				// visualmente oculto — solo se bloquea el click/touch mientras
				// no se ve, no el foco por teclado.
				className={`absolute right-[3.5%] top-[3.5%] grid h-[clamp(28px,3.4vw,44px)] w-[clamp(28px,3.4vw,44px)] cursor-pointer place-items-center rounded-sm border border-silver/10 bg-silver/[0.07] text-silver transition-opacity duration-300 hover:bg-silver/[0.14] ${
					controlsVisible ? "opacity-100" : "pointer-events-none opacity-0"
				}`}
			>
				<Maximize size="55%" />
			</button>

			{(status === "reconnecting" || netTrouble) && (
				<p
					data-testid="reconnecting-notice"
					className="absolute bottom-[4%] left-1/2 -translate-x-1/2 text-[clamp(11px,1.5vw,19px)] text-amber"
				>
					{t("screen.reconnecting")}
				</p>
			)}

			{DEBUG && Object.keys(debugInfo).length > 0 && (
				<DebugOverlay
					title="screen"
					rows={{
						...debugInfo,
						"jitter apply": jitterResult ?? "-",
						"ws status": status,
					}}
				/>
			)}
		</div>
	);
}
