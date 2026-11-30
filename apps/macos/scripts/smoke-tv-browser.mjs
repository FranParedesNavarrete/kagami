// "Tele" real: abre la web de kagami en Chromium (Playwright), pide un codigo
// y espera a que llegue video del emisor nativo. Imprime CODE=XXXX en cuanto
// lo tiene y, al final, el resultado medido en el <video>.
// Uso: node smoke-tv-browser.mjs <http-base-url> <segundos>
import { existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { createRequire } from "node:module";
const require = createRequire(
	new URL("../../server/package.json", import.meta.url),
);
const { chromium } = require("@playwright/test");

const base = process.argv[2];
const seconds = Number(process.argv[3] ?? 25);
const browser = await chromium.launch({
	args: ["--autoplay-policy=no-user-gesture-required"],
});
const page = await (await browser.newContext()).newPage();
// Cuenta las RTCPeerConnection que monta la tele y el id de sesion (`o=`) de
// cada oferta remota: una conexion NUEVA trae otro id (ver sdpSessionId).
await page.addInitScript(() => {
	window.__pcCount = 0;
	window.__offerIds = [];
	const Original = window.RTCPeerConnection;
	// biome-ignore lint/complexity/useArrowFunction: la pagina la invoca con `new`, y una flecha no es construible
	window.RTCPeerConnection = function (...args) {
		window.__pcCount += 1;
		const pc = new Original(...args);
		const setRemote = pc.setRemoteDescription.bind(pc);
		const setLocal = pc.setLocalDescription.bind(pc);
		pc.setLocalDescription = (description) => {
			const fmtp = /^a=fmtp:111 (.*)$/m.exec(description?.sdp ?? "");
			if (fmtp) window.__answerFmtp = fmtp[1];
			return setLocal(description);
		};
		pc.setRemoteDescription = (description) => {
			const match = /^o=\S+ (\S+) /m.exec(description?.sdp ?? "");
			if (match) window.__offerIds.push(`${window.__pcCount}:${match[1]}`);
			return setRemote(description);
		};
		return pc;
	};
	window.RTCPeerConnection.prototype = Original.prototype;
});
await page.goto(base);
await page.getByText("Show code").click();
const code = (await page.getByTestId("room-code").innerText()).trim();
console.log(`CODE=${code}`);

// TV_AUDIO_OUT=<fichero>: graba el audio recibido (Int16 estereo 48 kHz, L=R)
// con WebAudio para analizarlo; es el receptor real, no el de libwebrtc suelto.
const audioOut = process.env.TV_AUDIO_OUT;
if (audioOut) {
	await page.waitForFunction(
		() => (document.querySelector("video")?.videoWidth ?? 0) > 0,
		null,
		{ timeout: 20000 },
	);
	await page.evaluate(async () => {
		const video = document.querySelector("video");
		const ctx = new AudioContext({ sampleRate: 48000 });
		await ctx.resume();
		const source = ctx.createMediaStreamSource(video.srcObject);
		const node = ctx.createScriptProcessor(4096, 2, 1);
		window.__pcm = [];
		node.onaudioprocess = (event) => {
			window.__pcm.push(new Float32Array(event.inputBuffer.getChannelData(0)));
		};
		source.connect(node);
		node.connect(ctx.destination);
	});
}

const shotDir = process.env.TV_SHOT_DIR;
const marker = process.env.TV_MARKER ?? "";
let lastMarker = "";
const deadline = Date.now() + seconds * 1000;
let result = { width: 0, height: 0, advancing: false };
let lastTime = -1;
const sizes = [];
const timeline = [];
while (Date.now() < deadline) {
	await page.waitForTimeout(1000);
	// TV_SHOT_DIR + TV_MARKER: el emisor escribe el modo de aspecto en el fichero
	// marcador tras aplicarlo; cada cambio saca una captura de la pagina de la tele.
	if (shotDir && existsSync(marker)) {
		const mode = readFileSync(marker, "utf8").trim();
		if (mode && mode !== lastMarker) {
			lastMarker = mode;
			mkdirSync(shotDir, { recursive: true });
			const name = mode.replace(/[^a-z0-9]+/gi, "_");
			await page.screenshot({ path: `${shotDir}/aspect-${name}.png` });
			console.log(`SHOT aspect-${name}.png`);
		}
	}
	const sample = await page.evaluate(() => {
		const v = document.querySelector("video");
		return {
			width: v?.videoWidth ?? 0,
			height: v?.videoHeight ?? 0,
			time: v?.currentTime ?? 0,
		};
	});
	if (sample.width > 0) {
		const label = `${sample.width}x${sample.height}`;
		if (sizes.at(-1) !== label) {
			sizes.push(label);
			timeline.push(
				`${Math.round((Date.now() - (deadline - seconds * 1000)) / 1000)}s:${label}`,
			);
		}
		result = {
			width: sample.width,
			height: sample.height,
			advancing: sample.time > lastTime && lastTime >= 0,
		};
		lastTime = sample.time;
	}
}
console.log(
	`TV_RESULT width=${result.width} height=${result.height} advancing=${result.advancing}`,
);
if (audioOut) {
	const base64 = await page.evaluate(() => {
		const total = window.__pcm.reduce((n, c) => n + c.length, 0);
		const bytes = new Uint8Array(total * 4);
		const view = new DataView(bytes.buffer);
		let offset = 0;
		for (const chunk of window.__pcm) {
			for (const sample of chunk) {
				const value = Math.max(-1, Math.min(1, sample)) * 32767;
				view.setInt16(offset, value, true);
				view.setInt16(offset + 2, value, true);
				offset += 4;
			}
		}
		let binary = "";
		for (let i = 0; i < bytes.length; i += 0x8000) {
			binary += String.fromCharCode(...bytes.subarray(i, i + 0x8000));
		}
		return btoa(binary);
	});
	writeFileSync(audioOut, Buffer.from(base64, "base64"));
	console.log(`AUDIO_BYTES=${Buffer.from(base64, "base64").length}`);
}
const pcs = await page.evaluate(() => ({
	count: window.__pcCount,
	offers: window.__offerIds,
	answerFmtp: window.__answerFmtp,
}));
await browser.close();
console.log(`TV_SIZES ${timeline.join(" ")}`);
console.log(`TV_PEERS count=${pcs.count} offers=${pcs.offers.join(",")}`);
console.log(`TV_OPUS_ANSWER_FMTP ${pcs.answerFmtp}`);
// TV_EXPECT_SIZES=1920x1080,1280x720 exige ver esos tamaños en ese orden.
const expected = process.env.TV_EXPECT_SIZES;
if (expected && sizes.join(",") !== expected) {
	console.log(`TV_SIZES_MISMATCH expected=${expected} got=${sizes.join(",")}`);
	process.exit(1);
}
// TV_EXPECT_NEW_PEER=1 exige que la tele haya montado mas de una PeerConnection.
if (process.env.TV_EXPECT_NEW_PEER === "1" && pcs.count < 2) {
	console.log("TV_NEW_PEER_MISSING");
	process.exit(1);
}
// Una pantalla virtual vacia no emite frames (SCK solo envia al haber cambios):
// con TV_ALLOW_STATIC basta con que llegue la imagen.
const allowStatic = process.env.TV_ALLOW_STATIC === "1";
process.exit(result.width > 0 && (result.advancing || allowStatic) ? 0 : 1);
