import CVirtualDisplay
import CoreGraphics
import Foundation

// CONTRATO compartido con la app (apps/macos): la app solo usa estos
// tipos. Las firmas de VirtualDisplayConfig, VirtualDisplayError y de
// VirtualDisplay (displayID, config, init) no cambian; lo demas es ampliacion.

public struct VirtualDisplayConfig: Sendable, Equatable {
	public var width: Int
	public var height: Int
	public var refreshRate: Double
	public var hiDPI: Bool
	public var name: String

	public init(
		width: Int = 1920,
		height: Int = 1080,
		refreshRate: Double = 60,
		hiDPI: Bool = false,
		name: String = "kagami"
	) {
		self.width = width
		self.height = height
		self.refreshRate = refreshRate
		self.hiDPI = hiDPI
		self.name = name
	}
}

public enum VirtualDisplayError: Error, Sendable {
	case unsupported
	case creationFailed(String)
}

// Modo de la pantalla virtual. Con hiDPI, width/height son el tamano
// logico y los pixeles reales son el doble.
public struct VirtualDisplayMode: Sendable, Equatable {
	public var width: Int
	public var height: Int
	public var refreshRate: Double
	public var hiDPI: Bool

	public init(width: Int, height: Int, refreshRate: Double = 60, hiDPI: Bool = false) {
		self.width = width
		self.height = height
		self.refreshRate = refreshRate
		self.hiDPI = hiDPI
	}
}

// La pantalla vive mientras viva el objeto: al liberarlo, macOS la quita.
@MainActor
public final class VirtualDisplay {
	public let displayID: CGDirectDisplayID
	public let config: VirtualDisplayConfig

	// Modo aplicado actualmente (empieza siendo el de `config`).
	public private(set) var mode: VirtualDisplayMode

	// El handle ObjC libera la CGVirtualDisplay en su dealloc, asi que no
	// hace falta deinit (y se evita tocar estado aislado desde uno).
	private let handle: KGVirtualDisplayHandle

	// false si esta version de macOS ya no trae la API privada.
	public static var isSupported: Bool { KGVirtualDisplayHandle.isSupported() }

	public init(config: VirtualDisplayConfig) throws {
		guard Self.isSupported else { throw VirtualDisplayError.unsupported }
		guard config.width > 0, config.height > 0, config.refreshRate > 0 else {
			throw VirtualDisplayError.creationFailed("tamano o frecuencia invalidos")
		}
		do {
			handle = try KGVirtualDisplayHandle(
				name: config.name,
				width: UInt(config.width),
				height: UInt(config.height),
				refreshRate: config.refreshRate,
				hiDPI: config.hiDPI
			)
		} catch {
			throw VirtualDisplayError.creationFailed(error.localizedDescription)
		}
		self.config = config
		self.displayID = handle.displayID
		self.mode = VirtualDisplayMode(
			width: config.width, height: config.height,
			refreshRate: config.refreshRate, hiDPI: config.hiDPI
		)
	}

	// Cambia la resolucion. Ojo: un cambio de modo es justo lo que el
	// decodificador de la TV no tolera a mitad de stream.
	public func apply(mode newMode: VirtualDisplayMode) throws {
		guard newMode.width > 0, newMode.height > 0, newMode.refreshRate > 0 else {
			throw VirtualDisplayError.creationFailed("modo invalido")
		}
		do {
			try handle.applyWidth(
				UInt(newMode.width), height: UInt(newMode.height),
				refreshRate: newMode.refreshRate, hiDPI: newMode.hiDPI
			)
		} catch {
			throw VirtualDisplayError.creationFailed(error.localizedDescription)
		}
		mode = newMode
	}
}
