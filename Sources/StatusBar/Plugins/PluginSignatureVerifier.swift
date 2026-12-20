import Foundation
import Security

// Official plugins (`OfficialPlugins`) ship a `plugin.dylib` signed with StatusBar's certificate,
// using the manifest id as signing identifier. The loader checks that signature before dlopen.
// Releases of official plugins made before signing started are signed ad hoc only, so for now a
// failed check is reported and the plugin still loads (`PluginSignaturePolicy.officialPlugins`).
// Other plugins are not signature-checked; the lockfile checksum and the install confirmation
// cover them.

// MARK: - PluginSignaturePolicy

/// What the loader does with an official plugin whose signature does not verify.
enum PluginSignaturePolicy {
    /// Log a warning, tell the user, and load the plugin anyway.
    case warn
    /// Refuse to load the plugin (`PluginLoadError.untrustedSignature`).
    case reject

    /// The policy this release applies to official plugins.
    static let officialPlugins: Self = .warn
}

// MARK: - PluginSignatureFailure

/// Why an official plugin's dylib did not pass the signature check.
enum PluginSignatureFailure: Error, Equatable {
    /// The manifest id cannot be put into a code requirement.
    case unusableIdentifier
    /// The dylib carries no signature at all.
    case unsigned
    /// Signed ad hoc, without a certificate (official releases made before signing started).
    case adHocSigned
    /// Signed with a certificate StatusBar does not trust.
    case untrustedCertificate
    /// Signed with another signing identifier than the plugin's manifest id.
    case wrongIdentifier(String)
    /// The signature could not be read or checked, or the dylib was changed after it was signed.
    case invalidSignature(OSStatus)

    var reason: String {
        switch self {
        case .unusableIdentifier:
            "its plugin id cannot be checked against a signature"
        case .unsigned:
            "it is not signed"
        case .adHocSigned:
            "it is signed ad hoc, not with the StatusBar certificate"
        case .untrustedCertificate:
            "it is signed with a certificate other than StatusBar's"
        case let .wrongIdentifier(identifier):
            "it is signed as \"\(identifier)\", not as its plugin id"
        case let .invalidSignature(status):
            "its signature is not valid (OSStatus \(status))"
        }
    }
}

// MARK: - PluginSignatureVerifying

/// Checks an official plugin's dylib. A protocol so loader tests can stand in for real signatures.
protocol PluginSignatureVerifying: Sendable {
    /// Throws unless the dylib at `url` is signed by a trusted certificate with `identifier` as its
    /// signing identifier (`OfficialPlugins.signingRequirement(identifier:)`).
    func verify(dylibAt url: URL, identifier: String) throws(PluginSignatureFailure)
}

// MARK: - SecPluginSignatureVerifier

/// Checks with the Security framework: the dylib as it is on disk, every architecture, strictly.
struct SecPluginSignatureVerifier: PluginSignatureVerifying {
    func verify(dylibAt url: URL, identifier: String) throws(PluginSignatureFailure) {
        guard let requirementText = OfficialPlugins.signingRequirement(identifier: identifier) else {
            throw .unusableIdentifier
        }
        var requirement: SecRequirement?
        let requirementStatus = SecRequirementCreateWithString(requirementText as CFString, [], &requirement)
        guard requirementStatus == errSecSuccess, let requirement else {
            throw .invalidSignature(requirementStatus)
        }
        var staticCode: SecStaticCode?
        let createStatus = SecStaticCodeCreateWithPath(url as CFURL, [], &staticCode)
        guard createStatus == errSecSuccess, let staticCode else {
            throw .invalidSignature(createStatus)
        }
        let flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures)
        let validity = SecStaticCodeCheckValidity(staticCode, flags, requirement)
        guard validity != errSecSuccess else {
            return
        }
        throw Self.failure(validity, staticCode: staticCode, expectedIdentifier: identifier)
    }

    /// Tells the common failures apart from the signing information, which is only read after
    /// the check failed.
    private static func failure(
        _ status: OSStatus,
        staticCode: SecStaticCode,
        expectedIdentifier: String
    ) -> PluginSignatureFailure {
        if status == errSecCSUnsigned {
            return .unsigned
        }
        guard status == errSecCSReqFailed else {
            return .invalidSignature(status)
        }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info)
            == errSecSuccess,
            let info = info as? [String: Any]
        else {
            return .invalidSignature(status)
        }
        let certificates = info[kSecCodeInfoCertificates as String] as? [SecCertificate] ?? []
        if certificates.isEmpty {
            return .adHocSigned
        }
        if let identifier = info[kSecCodeInfoIdentifier as String] as? String, identifier != expectedIdentifier {
            return .wrongIdentifier(identifier)
        }
        // The signature is valid and names the plugin, so the requirement failed on the certificate.
        return .untrustedCertificate
    }
}
