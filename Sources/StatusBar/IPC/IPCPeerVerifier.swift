import Foundation
import Security

// The socket is mode 0600, so only processes of the same user can connect. That still includes
// any script or app the user runs, and IPC commands can make StatusBar run shell commands
// (toast actions) with the privacy permissions granted to StatusBar. So a connection is served
// only when the connecting process is the sbar CLI built and signed alongside this app.
//
// This identifies the program on the other end, not who started it or with which arguments: any
// process of the user can still run the genuine sbar. It keeps other programs from posing as sbar;
// it does not authorize what sbar asks for. Operations that load code must be approved in the app.

// MARK: - IPCPeerPolicy

/// What a connecting process must satisfy.
enum IPCPeerPolicy: Equatable {
    /// A code requirement the peer's running code must satisfy.
    case requirement(String)
    /// No client can be trusted; every connection is refused with this reason.
    case rejectAll(String)

    /// - Signed by a trusted certificate (release builds, or a local build signed with the same certificate):
    ///   the peer must carry `sbar`'s signing identifier and be signed by a trusted certificate. The same
    ///   certificate signs the app itself, so the identifier is what singles out `sbar`.
    /// - Otherwise (ad hoc `make run-dev` builds, or a build signed by some other certificate): there is no
    ///   certificate to pin, so the peer must be the exact `sbar` binary shipped next to this executable (same cdhash).
    ///   Rebuilding `sbar` while the app runs changes the cdhash; relaunch the app to pick it up.
    ///
    /// Under either policy, `IPCPeerVerifier` also requires the peer to be signed with the hardened runtime.
    static func make(
        ownCertificateSHA1: String?,
        trustedCertificateSHA1s: [String],
        bundledCLICdhash: String?
    ) -> Self {
        if let own = ownCertificateSHA1?.lowercased(),
           trustedCertificateSHA1s.contains(where: { $0.lowercased() == own })
        {
            let certificates = CodeSigning.leafCertificateRequirement(trustedCertificateSHA1s)
            return .requirement(#"identifier "\#(CodeSigning.cliIdentifier)" and (\#(certificates))"#)
        }
        guard let cdhash = bundledCLICdhash else {
            return .rejectAll("this StatusBar build has no signed sbar next to its executable")
        }
        return .requirement(#"cdhash H"\#(cdhash.lowercased())""#)
    }

    /// The policy for this process: its own signature, and the `sbar` next to its executable.
    static func current() -> Self {
        let executableDirectory = Bundle.main.executableURL?.deletingLastPathComponent()
        return make(
            ownCertificateSHA1: CodeSigning.ownLeafCertificateSHA1(),
            trustedCertificateSHA1s: CodeSigning.trustedCertificateSHA1s,
            bundledCLICdhash: executableDirectory.flatMap { CodeSigning.cdhash(ofCodeAt: $0.appendingPathComponent("sbar")) }
        )
    }
}

// MARK: - IPCPeerRejection

enum IPCPeerRejection: Error, Equatable {
    case policy(String)
    case noAuditToken(errno: Int32)
    case codeNotFound(OSStatus)
    case invalidRequirement(OSStatus)
    case requirementNotMet(OSStatus)
    case noSigningFlags(OSStatus)
    case notHardened

    /// Sent to the client, which prints it.
    var clientMessage: String {
        switch self {
        case let .policy(reason):
            "StatusBar refused the connection: \(reason)."
        case .codeNotFound,
             .invalidRequirement,
             .noAuditToken,
             .noSigningFlags:
            "StatusBar refused the connection: it could not check the client's code signature."
        case .notHardened,
             .requirementNotMet:
            "StatusBar refused the connection: the client is not the sbar bundled with this StatusBar. "
                + "Use the sbar inside StatusBar.app (Homebrew links it onto your PATH)."
        }
    }
}

// MARK: - CodeRequirementChecking

/// Checks a running process against a code requirement. A protocol so tests can stand in for real signatures.
protocol CodeRequirementChecking: Sendable {
    /// Validates the process's code against `requirement` and returns the flags of the signature it passed with.
    func check(auditToken: audit_token_t, requirement: String) throws(IPCPeerRejection) -> SecCodeSignatureFlags
}

// MARK: - SecCodeRequirementChecker

/// Checks with the Security framework: the code is looked up by audit token (not pid, which can be reused)
/// and its dynamic signature state is validated against the requirement.
struct SecCodeRequirementChecker: CodeRequirementChecking {
    func check(auditToken: audit_token_t, requirement: String) throws(IPCPeerRejection) -> SecCodeSignatureFlags {
        let tokenData = withUnsafeBytes(of: auditToken) { Data($0) }
        let attributes = [kSecGuestAttributeAudit: tokenData] as CFDictionary
        var code: SecCode?
        let copyStatus = SecCodeCopyGuestWithAttributes(nil, attributes, [], &code)
        guard copyStatus == errSecSuccess, let code else {
            throw .codeNotFound(copyStatus)
        }

        var secRequirement: SecRequirement?
        let requirementStatus = SecRequirementCreateWithString(requirement as CFString, [], &secRequirement)
        guard requirementStatus == errSecSuccess, let secRequirement else {
            throw .invalidRequirement(requirementStatus)
        }

        let validity = SecCodeCheckValidity(code, [], secRequirement)
        guard validity == errSecSuccess else {
            throw .requirementNotMet(validity)
        }

        // The static code of the object just validated, so the flags belong to the signature that passed.
        var staticCode: SecStaticCode?
        let staticStatus = SecCodeCopyStaticCode(code, [], &staticCode)
        guard staticStatus == errSecSuccess, let staticCode else {
            throw .noSigningFlags(staticStatus)
        }
        var info: CFDictionary?
        let infoStatus = SecCodeCopySigningInformation(staticCode, [], &info)
        guard infoStatus == errSecSuccess,
              let flags = (info as? [String: Any])?[kSecCodeInfoFlags as String] as? UInt32
        else {
            throw .noSigningFlags(infoStatus)
        }
        return SecCodeSignatureFlags(rawValue: flags)
    }
}

// MARK: - IPCPeerVerifier

struct IPCPeerVerifier: Sendable {
    let policy: IPCPeerPolicy
    var checker: any CodeRequirementChecking = SecCodeRequirementChecker()

    /// Throws when the process on the other end of the connected socket `fd` may not use IPC.
    func verify(clientFD fd: Int32) throws(IPCPeerRejection) {
        let requirement: String
        switch policy {
        case let .requirement(text):
            requirement = text
        case let .rejectAll(reason):
            throw .policy(reason)
        }
        guard let token = peerAuditToken(fd: fd) else {
            throw .noAuditToken(errno: errno)
        }
        let flags = try checker.check(auditToken: token, requirement: requirement)
        // Without the hardened runtime, DYLD_* variables can load other code into the process while its
        // signature stays valid. Copies of sbar from v0.20.4 and earlier, signed with the same certificate
        // but not hardened, are refused here too.
        guard flags.contains(.runtime) else {
            throw .notHardened
        }
    }
}

/// The audit token of the process on the other end of `fd`, taken when it connected. Leaves `errno` set on failure.
func peerAuditToken(fd: Int32) -> audit_token_t? {
    var token = audit_token_t()
    var length = socklen_t(MemoryLayout<audit_token_t>.size)
    guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &length) == 0 else {
        return nil
    }
    return token
}

/// The peer's pid, for logs only (`audit_token_t.val.5`). Not used for decisions: pids can be reused.
func ipcPeerPID(fd: Int32) -> pid_t? {
    peerAuditToken(fd: fd).map { pid_t(bitPattern: $0.val.5) }
}
