import Foundation
import Security

enum UpdateVerificationError: Error, Equatable {
	case unreadable
	case signature(OSStatus)
	case identifierMismatch(String?)
	case versionMismatch(String?)
	case runningAppUnsigned(OSStatus)
}

/// Comprueba que un `kagami.app` descargado es de verdad una version firmada
/// por el mismo certificado que la app en ejecucion.
enum UpdateVerifier {
	/// Requisito designado de la app en ejecucion (`identifier "es.kagami.mac" and
	/// certificate leaf = H"..."` con el certificado local). Con firma ad-hoc es un
	/// cdhash que ninguna otra build cumple: ahi la actualizacion se rechaza.
	static func runningAppRequirement() throws -> SecRequirement {
		var me: SecCode?
		var status = SecCodeCopySelf([], &me)
		guard status == errSecSuccess, let me else { throw UpdateVerificationError.runningAppUnsigned(status) }
		var staticMe: SecStaticCode?
		status = SecCodeCopyStaticCode(me, [], &staticMe)
		guard status == errSecSuccess, let staticMe else { throw UpdateVerificationError.runningAppUnsigned(status) }
		var requirement: SecRequirement?
		status = SecCodeCopyDesignatedRequirement(staticMe, [], &requirement)
		guard status == errSecSuccess, let requirement else { throw UpdateVerificationError.runningAppUnsigned(status) }
		return requirement
	}

	/// Valida firma estricta de todas las arquitecturas y del codigo anidado,
	/// que cumpla `requirement`, y que identificador y version sean los esperados.
	static func verify(app: URL, requirement: SecRequirement, bundleIdentifier: String, version: String) throws {
		var code: SecStaticCode?
		guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code else {
			throw UpdateVerificationError.unreadable
		}
		let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate | kSecCSCheckNestedCode)
		let status = SecStaticCodeCheckValidity(code, flags, requirement)
		guard status == errSecSuccess else { throw UpdateVerificationError.signature(status) }

		let info = Bundle(url: app)?.infoDictionary
		let identifier = info?["CFBundleIdentifier"] as? String
		guard identifier == bundleIdentifier else { throw UpdateVerificationError.identifierMismatch(identifier) }
		let shortVersion = info?["CFBundleShortVersionString"] as? String
		guard shortVersion == version else { throw UpdateVerificationError.versionMismatch(shortVersion) }
	}

	static func describe(_ status: OSStatus) -> String {
		(SecCopyErrorMessageString(status, nil) as String?) ?? "OSStatus \(status)"
	}
}
