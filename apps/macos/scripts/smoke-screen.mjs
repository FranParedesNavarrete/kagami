// "Pantalla" falsa para la prueba de humo: crea una sala, imprime el codigo,
// contesta a la oferta del emisor y comprueba lo que el server le relaya.
// Usa el WebSocket global de Node 22.
const url = process.argv[2];
const ws = new WebSocket(url);
const seen = {
	offer: false,
	ice: false,
	peerLeft: false,
	disconnected: false,
	resumed: false,
	offers: 0,
};

ws.onopen = () => ws.send(JSON.stringify({ type: "create-room" }));
ws.onmessage = (ev) => {
	const msg = JSON.parse(ev.data);
	switch (msg.type) {
		case "room-created":
			console.log(`CODE=${msg.code}`);
			break;
		case "peer-joined":
			console.log("screen: peer-joined");
			break;
		case "peer-disconnected":
			seen.disconnected = true;
			console.log(`screen: peer-disconnected graceMs=${msg.graceMs}`);
			break;
		case "peer-resumed":
			seen.resumed = true;
			console.log("screen: peer-resumed");
			break;
		case "offer":
			seen.offers += 1;
			seen.offer = msg.sdp?.type === "offer" && typeof msg.sdp.sdp === "string";
			console.log(`screen: offer received valid=${seen.offer}`);
			ws.send(
				JSON.stringify({
					type: "answer",
					sdp: { type: "answer", sdp: "v=0\r\ns=answer\r\n" },
				}),
			);
			ws.send(
				JSON.stringify({
					type: "ice",
					candidate: {
						candidate: "candidate:9 1 udp 1 10.0.0.9 9999 typ host",
						sdpMid: "0",
						sdpMLineIndex: 0,
					},
				}),
			);
			break;
		case "ice":
			seen.ice =
				typeof msg.candidate?.candidate === "string" &&
				msg.candidate.sdpMLineIndex === 0;
			console.log(`screen: ice received valid=${seen.ice}`);
			break;
		case "peer-left":
			seen.peerLeft = true;
			console.log("screen: peer-left");
			console.log(
				`screen: offers=${seen.offers} disconnected=${seen.disconnected} resumed=${seen.resumed}`,
			);
			console.log(
				seen.offer && seen.ice && seen.peerLeft ? "SCREEN_OK" : "SCREEN_FAIL",
			);
			ws.close();
			process.exit(seen.offer && seen.ice ? 0 : 1);
	}
};
ws.onerror = (e) => {
	console.error("screen ws error", e.message ?? e);
	process.exit(2);
};
setTimeout(() => {
	console.error("screen: timeout");
	process.exit(3);
}, 20000);
