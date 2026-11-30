// "Tele" real: abre la web de kagami en Chromium (Playwright), pide un codigo
// y espera a que llegue video del emisor nativo. Imprime CODE=XXXX en cuanto
// lo tiene y, al final, el resultado medido en el <video>.
// Uso: node smoke-tv-browser.mjs <http-base-url> <segundos>
import { createRequire } from "node:module";
const require = createRequire(
	new URL("../../server/package.json", import.meta.url),
);
const { chromium } = require("@playwright/test");

const base = process.argv[2];
const seconds = Number(process.argv[3] ?? 25);
const browser = await chromium.launch();
const page = await (await browser.newContext()).newPage();
await page.goto(base);
await page.getByText("Show code").click();
const code = (await page.getByTestId("room-code").innerText()).trim();
console.log(`CODE=${code}`);

const deadline = Date.now() + seconds * 1000;
let result = { width: 0, height: 0, advancing: false };
let lastTime = -1;
while (Date.now() < deadline) {
	await page.waitForTimeout(1000);
	const sample = await page.evaluate(() => {
		const v = document.querySelector("video");
		return {
			width: v?.videoWidth ?? 0,
			height: v?.videoHeight ?? 0,
			time: v?.currentTime ?? 0,
		};
	});
	if (sample.width > 0) {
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
await browser.close();
// Una pantalla virtual vacia no emite frames (SCK solo envia al haber cambios):
// con TV_ALLOW_STATIC basta con que llegue la imagen.
const allowStatic = process.env.TV_ALLOW_STATIC === "1";
process.exit(result.width > 0 && (result.advancing || allowStatic) ? 0 : 1);
