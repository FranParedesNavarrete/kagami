// swift-tools-version: 6.0
import PackageDescription

let package = Package(
	name: "kagami-mac",
	platforms: [.macOS(.v14)],
	products: [
		.executable(name: "KagamiMac", targets: ["KagamiMac"]),
		.library(name: "KagamiCore", targets: ["KagamiCore"]),
		.library(name: "KagamiMedia", targets: ["KagamiMedia"]),
	],
	dependencies: [
		// Version exacta: el binario de libwebrtc cambia de API entre majors.
		.package(url: "https://github.com/stasel/WebRTC.git", exact: "158.0.0"),
		.package(path: "Packages/KagamiVirtualDisplay"),
	],
	targets: [
		.target(name: "KagamiCore"),
		// Dispositivo de audio de libwebrtc alimentado por ScreenCaptureKit.
		.target(
			name: "KagamiAudioBridge",
			dependencies: [.product(name: "WebRTC", package: "WebRTC")]
		),
		.target(
			name: "KagamiMedia",
			dependencies: [
				"KagamiCore",
				"KagamiAudioBridge",
				.product(name: "WebRTC", package: "WebRTC"),
				.product(name: "KagamiVirtualDisplay", package: "KagamiVirtualDisplay"),
			]
		),
		// Menu de barra, ventanas y delegado de la app; en libreria para poder testearlo.
		.target(
			name: "KagamiUI",
			dependencies: [
				"KagamiCore",
				"KagamiMedia",
				.product(name: "KagamiVirtualDisplay", package: "KagamiVirtualDisplay"),
			]
		),
		.executableTarget(name: "KagamiMac", dependencies: ["KagamiUI"]),
		// Cliente de humo: une una sala real por WS y envia una oferta,
		// sin captura ni WebRTC. Solo para verificar la interoperabilidad.
		.executableTarget(name: "kagami-smoke", dependencies: ["KagamiCore"]),
		// Prueba en proceso de la tuberia de medios (frames y audio sinteticos
		// -> VideoToolbox/Opus -> receptor libwebrtc), sin tele ni permisos.
		.executableTarget(
			name: "kagami-selftest",
			dependencies: [
				"KagamiCore", "KagamiMedia", "KagamiAudioBridge",
				.product(name: "WebRTC", package: "WebRTC"),
				.product(name: "KagamiVirtualDisplay", package: "KagamiVirtualDisplay"),
			]
		),
		.testTarget(name: "KagamiCoreTests", dependencies: ["KagamiCore"]),
		.testTarget(
			name: "KagamiAudioTests",
			dependencies: ["KagamiAudioBridge", .product(name: "WebRTC", package: "WebRTC")]
		),
		.testTarget(name: "KagamiUITests", dependencies: ["KagamiUI", "KagamiCore", "KagamiMedia"]),
	]
)
