import { expect, test } from "@playwright/test";

test("movie mode is remembered, shows the encoder in the stats and tells the TV the jitter-buffer target", async ({
	browser,
}) => {
	const screenCtx = await browser.newContext();
	const senderCtx = await browser.newContext();
	const screen = await screenCtx.newPage();
	const sender = await senderCtx.newPage();

	// ?debug=1: la vista pantalla muestra el buffer de jitter objetivo que
	// le llego por señalizacion (no que la tele lo aplique: eso exige la
	// tele fisica, ver docs/webrtc-quality.md).
	await screen.goto("/?debug=1");
	await screen.getByText("Show code").click();
	const code = (await screen.getByTestId("room-code").innerText()).trim();

	await sender.goto(`/?code=${code}`);
	await sender.getByRole("button", { name: "Movie" }).click();
	await expect(sender.getByRole("button", { name: "Movie" })).toHaveAttribute(
		"aria-pressed",
		"true",
	);
	// Se guarda como el resto de presets (recargar no sirve de prueba: el
	// codigo de una sala emparejada muere al recargar el emisor; la lectura
	// al arrancar esta cubierta en lib/movieMode.test.ts).
	expect(
		await sender.evaluate(() => localStorage.getItem("kagami-profile")),
	).toBe("movie");

	await sender.getByText("Share screen").click();
	await expect(screen.getByTestId("video-wrapper")).not.toHaveClass(/hidden/, {
		timeout: 15_000,
	});
	await expect(screen.getByText("jitter target: 400 ms")).toBeVisible({
		timeout: 10_000,
	});

	await sender.getByText("Statistics").click();
	await expect(sender.getByTestId("stats-encoder")).not.toHaveText(/—/, {
		timeout: 10_000,
	});

	await screenCtx.close();
	await senderCtx.close();
});
