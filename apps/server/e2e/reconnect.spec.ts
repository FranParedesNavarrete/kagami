import { type Page, expect, test } from "@playwright/test";

// Un corte de red se simula en el TRANSPORTE (el WebSocket de la pagina se
// cierra con un codigo no deliberado, 3000, que es lo que ve el server
// ante un corte sin cierre limpio), nunca tocando el codigo de la app: el
// server real, las vistas reales y el peer connection real. Un cierre
// "limpio" (1000/1001, como cerrar la pestaña) sigue matando la sala y
// esta cubierto en mirror.spec.ts.

interface WsProbe {
	// Corta el socket actual como lo haria un parpadeo de Wi-Fi.
	drop(): void;
	connections(): number;
	sent(): string[];
}

async function proxyWs(page: Page): Promise<WsProbe> {
	let connections = 0;
	const sent: string[] = [];
	let dropCurrent: () => void = () => {};
	await page.routeWebSocket(/\/ws$/, (ws) => {
		connections += 1;
		const server = ws.connectToServer();
		ws.onMessage((m) => {
			sent.push(String(m));
			server.send(m);
		});
		server.onMessage((m) => ws.send(m));
		dropCurrent = () => {
			server.close({ code: 3000 });
			ws.close({ code: 3000 });
		};
	});
	return {
		drop: () => dropCurrent(),
		connections: () => connections,
		sent: () => sent,
	};
}

async function startMirror(
	screenProbeFirst: boolean,
	browser: import("@playwright/test").Browser,
) {
	const screenCtx = await browser.newContext();
	const senderCtx = await browser.newContext();
	const screen = await screenCtx.newPage();
	const sender = await senderCtx.newPage();
	const screenProbe = screenProbeFirst ? await proxyWs(screen) : null;
	const senderProbe = screenProbeFirst ? null : await proxyWs(sender);

	await screen.goto("/");
	await screen.getByText("Show code").click();
	const code = (await screen.getByTestId("room-code").innerText()).trim();
	await sender.goto(`/?code=${code}`);
	await sender.getByText("Share screen").click();
	await expect(screen.getByTestId("video-wrapper")).not.toHaveClass(/hidden/, {
		timeout: 15_000,
	});
	return {
		screenCtx,
		senderCtx,
		screen,
		sender,
		code,
		screenProbe,
		senderProbe,
	};
}

const videoTime = (page: Page) =>
	page.evaluate(() => document.querySelector("video")?.currentTime ?? 0);

test("a signaling blip on the sender's WebSocket does not end the mirror: it reconnects and resumes the same room", async ({
	browser,
}) => {
	const { screenCtx, senderCtx, screen, sender, code, senderProbe } =
		await startMirror(false, browser);
	const probe = senderProbe as WsProbe;
	expect(probe.connections()).toBe(1);
	const before = await videoTime(screen);

	probe.drop();

	// el emisor vuelve solo, con resume-room, sin pedir nada al usuario
	await expect.poll(() => probe.connections(), { timeout: 10_000 }).toBe(2);
	await expect
		.poll(() => probe.sent().some((m) => JSON.parse(m).type === "resume-room"))
		.toBe(true);
	await expect(sender.getByText("Stop sharing")).toBeVisible();
	await expect(sender.getByText(/no longer works/i)).not.toBeVisible();

	// la pantalla nunca perdio la sala: sigue mostrando video, sin codigo nuevo
	await expect(screen.getByTestId("video-wrapper")).not.toHaveClass(/hidden/);
	await expect(screen.getByTestId("room-code")).not.toBeVisible();
	await expect
		.poll(() => videoTime(screen), { timeout: 10_000 })
		.toBeGreaterThan(before);

	// y la sala sigue siendo la misma: un tercero no puede unirse con el codigo
	const otherCtx = await browser.newContext();
	const other = await otherCtx.newPage();
	await other.goto(`/?code=${code}`);
	await expect(other.getByText(/already has a sender/i)).toBeVisible({
		timeout: 10_000,
	});
	await otherCtx.close();

	await screenCtx.close();
	await senderCtx.close();
});

test("a signaling blip on the screen's WebSocket does not end the mirror either", async ({
	browser,
}) => {
	const { screenCtx, senderCtx, screen, sender, screenProbe } =
		await startMirror(true, browser);
	const probe = screenProbe as WsProbe;
	const before = await videoTime(screen);

	probe.drop();

	await expect.poll(() => probe.connections(), { timeout: 10_000 }).toBe(2);
	await expect
		.poll(() => probe.sent().some((m) => JSON.parse(m).type === "resume-room"))
		.toBe(true);
	// el emisor no recibe peer-left: sigue compartiendo con la misma sala
	await expect(sender.getByText("Stop sharing")).toBeVisible();
	await expect(sender.getByText(/no longer works/i)).not.toBeVisible();
	await expect(screen.getByTestId("video-wrapper")).not.toHaveClass(/hidden/);
	await expect
		.poll(() => videoTime(screen), { timeout: 10_000 })
		.toBeGreaterThan(before);

	await screenCtx.close();
	await senderCtx.close();
});
