import CryptoKit
import Foundation
import Security

// MARK: - CodeSigning

/// Facts about StatusBar's own code signature, shared by everything that has to tell
/// code built by this project from other code.
enum CodeSigning {
    /// SHA-1 fingerprints of the certificates that sign official builds ("StatusBar Self-Signed").
    /// Pinned by fingerprint, not by name: anyone can create a self-signed certificate with the same name.
    static let trustedCertificateSHA1s: [String] = [
        "25f2829e44f7257e5a556082dfd719830ab22d50",
    ]

    /// Signing identifier of the bundled `sbar` (`CLI_IDENTIFIER` in the Makefile). Releases up to v0.20.4
    /// signed it without one, so codesign used the file name, `sbar`.
    static let cliIdentifier = "io.github.hytfjwr.StatusBar.sbar"

    /// A code requirement that holds for code whose leaf certificate is one of `sha1s`.
    static func leafCertificateRequirement(_ sha1s: [String]) -> String {
        sha1s.map { #"certificate leaf = H"\#($0.lowercased())""# }.joined(separator: " or ")
    }

    /// SHA-1 (lowercase hex) of the leaf certificate this process is signed with,
    /// or `nil` when it is signed ad hoc or not at all.
    static func ownLeafCertificateSHA1() -> String? {
        var code: SecCode?
        var staticCode: SecStaticCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode
        else {
            return nil
        }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let certificates = (info as? [String: Any])?[kSecCodeInfoCertificates as String] as? [SecCertificate],
              let leaf = certificates.first
        else {
            return nil
        }
        let der = SecCertificateCopyData(leaf) as Data
        return hex(Insecure.SHA1.hash(data: der))
    }

    /// cdhash (lowercase hex) of the code at `url` as signed on disk, or `nil` when it is unsigned or missing.
    static func cdhash(ofCodeAt url: URL) -> String? {
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &staticCode) == errSecSuccess, let staticCode else {
            return nil
        }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, [], &info) == errSecSuccess,
              let unique = (info as? [String: Any])?[kSecCodeInfoUnique as String] as? Data
        else {
            return nil
        }
        return hex(unique)
    }

    private static func hex(_ bytes: some Sequence<UInt8>) -> String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - OfficialPlugins

/// Plugins published by this project. Their `plugin.dylib` is signed with one of
/// `CodeSigning.trustedCertificateSHA1s`, with the plugin's manifest id as signing identifier.
enum OfficialPlugins {
    /// GitHub owner of the official plugin repositories. Compared case-insensitively, as GitHub does.
    static let owner = "hytfjwr"
    /// Every official plugin repository's name starts with this. Compared case-insensitively.
    static let repoPrefix = "statusbar-plugin-"

    /// Whether `record` is a plugin installed from an official repository. Decided by where the plugin
    /// was installed from, never by its manifest, which the plugin writes itself. A local plugin (placed
    /// in the plugins folder by hand, such as a `make dev` build) is never official, whatever it claims.
    static func isOfficial(_ record: InstalledPluginRecord?) -> Bool {
        guard let record, !record.isLocal,
              let url = record.githubURL,
              let repository = GitHubRepository(url: url)
        else {
            return false
        }
        return repository.owner.lowercased() == owner.lowercased()
            && repository.repo.lowercased().hasPrefix(repoPrefix.lowercased())
    }

    /// The code requirement an official plugin's dylib must satisfy: signed by a trusted certificate,
    /// with `identifier` (the manifest id) as signing identifier, so one official plugin's dylib cannot
    /// pass as another's. `nil` when `identifier` has characters outside the manifest id's
    /// `[A-Za-z0-9._-]`: those could end the quoted string, so no requirement is built from it.
    static func signingRequirement(identifier: String) -> String? {
        guard identifier.wholeMatch(of: /^[a-zA-Z0-9._-]+$/) != nil else {
            return nil
        }
        let certificates = CodeSigning.leafCertificateRequirement(CodeSigning.trustedCertificateSHA1s)
        return #"identifier "\#(identifier)" and (\#(certificates))"#
    }
}
