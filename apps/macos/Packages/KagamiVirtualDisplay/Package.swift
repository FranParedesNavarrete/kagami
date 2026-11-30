// swift-tools-version: 6.0
import PackageDescription

// Pantalla virtual (CGVirtualDisplay, API privada de macOS). Paquete
// aparte para que la app dependa solo de la API publica de abajo.
let package = Package(
	name: "KagamiVirtualDisplay",
	platforms: [.macOS(.v14)],
	products: [
		.library(name: "KagamiVirtualDisplay", targets: ["KagamiVirtualDisplay"]),
		.executable(name: "vdisplay-demo", targets: ["vdisplay-demo"]),
	],
	targets: [
		// Declara las interfaces privadas y envuelve su uso en ObjC, para que
		// Swift 6 no tenga que tocar clases sin anotaciones de concurrencia.
		.target(
			name: "CVirtualDisplay",
			linkerSettings: [.linkedFramework("CoreGraphics")]
		),
		.target(name: "KagamiVirtualDisplay", dependencies: ["CVirtualDisplay"]),
		.executableTarget(name: "vdisplay-demo", dependencies: ["KagamiVirtualDisplay"]),
	]
)
