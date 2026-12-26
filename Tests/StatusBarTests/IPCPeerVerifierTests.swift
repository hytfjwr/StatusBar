import Foundation
import Security
@testable import StatusBar
import StatusBarKit
import Testing

struct IPCPeerVerifierTests {

    private static let releaseSHA1 = "25f2829e44f7257e5a556082dfd719830ab22d50"
    private static let otherSHA1 = "0123456789abcdef0123456789abcdef01234567"
    private static let cliCdhash = "a9f30157e11669a96567417b9f14b90ff0d4c924"

    /// Stands in for the Security framework: answers with a fixed verdict and signature flags,
    /// and records what it was asked.
    private final class FakeChecker: CodeRequirementChecking, @unchecked Sendable {
        let rejection: IPCPeerRejection?
        let flags: SecCodeSignatureFlags
        private(set) var requirements: [String] = []
        private(set) var pids: [pid_t] = []

        init(rejecting rejection: IPCPeerRejection? = nil, flags: SecCodeSignatureFlags = .runtime) {
            self.rejection = rejection
            self.flags = flags
        }

        func check(auditToken: audit_token_t, requirement: String) throws(IPCPeerRejection) -> SecCodeSignatureFlags {
            requirements.append(requirement)
            pids.append(pid_t(bitPattern: auditToken.val.5))
            if let rejection {
                throw rejection
            }
            return flags
        }
    }

    // MARK: - Policy

    @Test("A build signed by a trusted certificate requires sbar's identifier and the same certificate from clients")
    func trustedCertificatePolicy() {
        let policy = IPCPeerPolicy.make(
            ownCertificateSHA1: Self.releaseSHA1.uppercased(),
            trustedCertificateSHA1s: [Self.releaseSHA1, Self.otherSHA1],
            bundledCLICdhash: Self.cliCdhash
        )
        #expect(policy == .requirement(
            #"identifier "io.github.hytfjwr.StatusBar.sbar" and "#
                + #"(certificate leaf = H"\#(Self.releaseSHA1)" or certificate leaf = H"\#(Self.otherSHA1)")"#
        ))
    }

    @Test("An ad hoc build accepts only the sbar next to its executable", arguments: [nil, otherSHA1])
    func adHocPolicy(ownCertificateSHA1: String?) {
        let policy = IPCPeerPolicy.make(
            ownCertificateSHA1: ownCertificateSHA1,
            trustedCertificateSHA1s: [Self.releaseSHA1],
            bundledCLICdhash: Self.cliCdhash.uppercased()
        )
        #expect(policy == .requirement(#"cdhash H"\#(Self.cliCdhash)""#))
    }

    @Test("An ad hoc build without a signed sbar refuses every client")
    func adHocWithoutCLIPolicy() {
        let policy = IPCPeerPolicy.make(
            ownCertificateSHA1: nil,
            trustedCertificateSHA1s: [Self.releaseSHA1],
            bundledCLICdhash: nil
        )
        guard case .rejectAll = policy else {
            Issue.record("Expected .rejectAll, got \(policy)")
            return
        }
    }

    @Test("The release policy builds a valid code requirement")
    func releasePolicyIsAValidRequirement() {
        let policy = IPCPeerPolicy.make(
            ownCertificateSHA1: Self.releaseSHA1,
            trustedCertificateSHA1s: CodeSigning.trustedCertificateSHA1s,
            bundledCLICdhash: nil
        )
        guard case let .requirement(text) = policy else {
            Issue.record("Expected .requirement, got \(policy)")
            return
        }
        var requirement: SecRequirement?
        #expect(SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess)
        #expect(text.contains(Self.releaseSHA1))
    }

    // MARK: - Verifier

    @Test("An accepted peer is checked by its audit token against the policy's requirement")
    func verifierAccepts() throws {
        let (server, client) = try connectedPair()
        defer { close(server); close(client) }
        let checker = FakeChecker()
        let verifier = IPCPeerVerifier(policy: .requirement("cdhash H\"00\""), checker: checker)

        try verifier.verify(clientFD: server)

        #expect(checker.requirements == ["cdhash H\"00\""])
        #expect(checker.pids == [getpid()])
    }

    @Test("A peer that fails the check is rejected")
    func verifierRejects() throws {
        let (server, client) = try connectedPair()
        defer { close(server); close(client) }
        let verifier = IPCPeerVerifier(
            policy: .requirement("cdhash H\"00\""),
            checker: FakeChecker(rejecting: .requirementNotMet(errSecCSReqFailed))
        )

        #expect(throws: IPCPeerRejection.requirementNotMet(errSecCSReqFailed)) {
            try verifier.verify(clientFD: server)
        }
    }

    @Test("A peer that passes the requirement without the hardened runtime is rejected")
    func verifierRejectsWithoutRuntime() throws {
        let (server, client) = try connectedPair()
        defer { close(server); close(client) }
        let verifier = IPCPeerVerifier(policy: .requirement("cdhash H\"00\""), checker: FakeChecker(flags: .adhoc))

        #expect(throws: IPCPeerRejection.notHardened) {
            try verifier.verify(clientFD: server)
        }
    }

    @Test("A reject-all policy refuses without checking the peer")
    func verifierRejectAll() throws {
        let (server, client) = try connectedPair()
        defer { close(server); close(client) }
        let checker = FakeChecker()
        let verifier = IPCPeerVerifier(policy: .rejectAll("no sbar"), checker: checker)

        #expect(throws: IPCPeerRejection.policy("no sbar")) {
            try verifier.verify(clientFD: server)
        }
        #expect(checker.requirements.isEmpty)
    }

    @Test("A descriptor that is not a socket has no peer and is rejected")
    func verifierWithoutPeer() throws {
        var fds: [Int32] = [0, 0]
        try #require(pipe(&fds) == 0)
        defer { close(fds[0]); close(fds[1]) }
        let verifier = IPCPeerVerifier(policy: .requirement("cdhash H\"00\""), checker: FakeChecker())

        #expect(throws: IPCPeerRejection.noAuditToken(errno: ENOTSOCK)) {
            try verifier.verify(clientFD: fds[0])
        }
    }

    // MARK: - Security framework

    // The peer in these tests is this test process. Whether it runs with the hardened runtime depends on
    // the toolchain, so they call the checker directly and compare its flags with the signature on disk.

    @Test("The Security checker accepts a peer whose identifier and cdhash match and returns its flags")
    func securityCheckerAccepts() throws {
        let own = try ownSignature()
        let (server, client) = try connectedPair()
        defer { close(server); close(client) }
        let token = try #require(peerAuditToken(fd: server))

        let flags = try SecCodeRequirementChecker().check(
            auditToken: token,
            requirement: #"identifier "\#(own.identifier)" and cdhash H"\#(own.cdhash)""#
        )
        #expect(flags == own.flags)
    }

    @Test("The Security checker rejects a peer with another identifier, even when its cdhash matches")
    func securityCheckerRejectsIdentifierMismatch() throws {
        let own = try ownSignature()
        try #require(own.identifier != CodeSigning.cliIdentifier)
        let (server, client) = try connectedPair()
        defer { close(server); close(client) }
        let token = try #require(peerAuditToken(fd: server))

        #expect(throws: IPCPeerRejection.requirementNotMet(errSecCSReqFailed)) {
            try SecCodeRequirementChecker().check(
                auditToken: token,
                requirement: #"identifier "\#(CodeSigning.cliIdentifier)" and cdhash H"\#(own.cdhash)""#
            )
        }
    }

    @Test("The Security checker rejects a peer not signed by the release certificate")
    func securityCheckerRejectsOtherCertificate() throws {
        let (server, client) = try connectedPair()
        defer { close(server); close(client) }
        let token = try #require(peerAuditToken(fd: server))

        #expect(throws: IPCPeerRejection.requirementNotMet(errSecCSReqFailed)) {
            try SecCodeRequirementChecker().check(
                auditToken: token,
                requirement: CodeSigning.leafCertificateRequirement([Self.releaseSHA1])
            )
        }
    }

    // MARK: - Server

    @Test("A rejected client gets a readable error and the connection is closed")
    @MainActor
    func serverRejectsClient() throws {
        let (server, client) = try connectedPair()
        defer { close(client) }
        let verifier = IPCPeerVerifier(
            policy: .requirement("cdhash H\"00\""),
            checker: FakeChecker(rejecting: .requirementNotMet(errSecCSReqFailed))
        )
        let request = IPCRequest(requestID: "req-1", command: .list)
        #expect(try IPCFraming.writeFrame(fd: client, data: IPCFraming.encode(request)))

        handleClient(fd: server, dispatcher: CommandDispatcher(), verifier: verifier)

        try expectRejection(client: client, IPCPeerRejection.requirementNotMet(errSecCSReqFailed))
    }

    @Test("A rejected client that sends nothing is answered at once, without waiting to read a request")
    @MainActor
    func serverRejectsSilentClient() throws {
        let (server, client) = try connectedPair()
        defer { close(client) }
        let verifier = IPCPeerVerifier(policy: .rejectAll("no sbar"), checker: FakeChecker())

        let start = ContinuousClock.now
        handleClient(fd: server, dispatcher: CommandDispatcher(), verifier: verifier)

        try expectRejection(client: client, IPCPeerRejection.policy("no sbar"))
        // The server's read timeout is 5 seconds; a server that waited for the request would take that long.
        #expect(ContinuousClock.now - start < .seconds(4))
    }

    @Test("A client with another signing identifier is refused over the socket")
    @MainActor
    func serverRejectsIdentifierMismatch() throws {
        let own = try ownSignature()
        let (server, client) = try connectedPair()
        defer { close(client) }
        // The real Security checker; this test process's cdhash matches, its identifier does not.
        let verifier = IPCPeerVerifier(
            policy: .requirement(#"identifier "\#(CodeSigning.cliIdentifier)" and cdhash H"\#(own.cdhash)""#)
        )
        #expect(try IPCFraming.writeFrame(fd: client, data: IPCFraming.encode(IPCRequest(requestID: "req-3", command: .list))))

        handleClient(fd: server, dispatcher: CommandDispatcher(), verifier: verifier)

        try expectRejection(client: client, IPCPeerRejection.requirementNotMet(errSecCSReqFailed))
    }

    @Test("A client without the hardened runtime is refused over the socket")
    @MainActor
    func serverRejectsUnhardenedClient() throws {
        let (server, client) = try connectedPair()
        defer { close(client) }
        let verifier = IPCPeerVerifier(policy: .requirement("cdhash H\"00\""), checker: FakeChecker(flags: []))
        #expect(try IPCFraming.writeFrame(fd: client, data: IPCFraming.encode(IPCRequest(requestID: "req-4", command: .list))))

        handleClient(fd: server, dispatcher: CommandDispatcher(), verifier: verifier)

        try expectRejection(client: client, IPCPeerRejection.notHardened)
    }

    @Test("Accepted sockets do not raise SIGPIPE")
    func acceptedSocketsDoNotRaiseSIGPIPE() throws {
        let (server, client) = try connectedPair()
        defer { close(server) }
        #expect(disableSIGPIPE(fd: server))
        var value: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        #expect(getsockopt(server, SOL_SOCKET, SO_NOSIGPIPE, &value, &length) == 0)
        #expect(value != 0)

        close(client)
        expectPeerClosed(fd: server)

        // Without SO_NOSIGPIPE this write would kill the test process.
        var byte: UInt8 = 0
        let written = write(server, &byte, 1)
        let error = errno
        #expect(written == -1)
        #expect(error == EPIPE)
    }

    @Test("An accepted client reaches the dispatcher")
    @MainActor
    func serverAcceptsClient() async throws {
        let (server, client) = try connectedPair()
        defer { close(client) }
        let verifier = IPCPeerVerifier(policy: .requirement("cdhash H\"00\""), checker: FakeChecker())
        // A version mismatch is answered by the dispatcher itself, without touching app state.
        let request = IPCRequest(version: ipcProtocolVersion + 1, requestID: "req-2", command: .list)
        #expect(try IPCFraming.writeFrame(fd: client, data: IPCFraming.encode(request)))

        handleClient(fd: server, dispatcher: CommandDispatcher(), verifier: verifier)

        // The dispatcher runs on the main actor, so wait for the response off it.
        let response = try #require(await Task.detached { try IPCFraming.readFrame(fd: client, as: IPCResponse.self) }.value)
        #expect(response.result == .failure(.versionMismatch(
            serverVersion: ipcProtocolVersion,
            clientVersion: ipcProtocolVersion + 1
        )))
    }

    // MARK: - Helpers

    /// Reads the server's rejection on `client` and expects the connection to be closed after it.
    private func expectRejection(client: Int32, _ rejection: IPCPeerRejection) throws {
        let response = try #require(try IPCFraming.readFrame(fd: client, as: IPCResponse.self))
        #expect(response.requestID.isEmpty)
        #expect(response.result == .failure(.internalError(rejection.clientMessage)))
        expectPeerClosed(fd: client)
    }

    /// Waits for the end of the stream on `fd`. Closing the other side is not enough for that: a child
    /// process that another test is spawning holds a copy of the socket until its exec, and while it does,
    /// the socket still counts as open and accepts writes.
    private func expectPeerClosed(fd: Int32) {
        var byte: UInt8 = 0
        #expect(read(fd, &byte, 1) == 0)
    }

    /// The signing identifier, cdhash and flags of this test process's executable, as signed on disk.
    private func ownSignature() throws -> (identifier: String, cdhash: String, flags: SecCodeSignatureFlags) {
        let executable = try #require(Bundle.main.executableURL)
        let cdhash = try #require(CodeSigning.cdhash(ofCodeAt: executable))
        var staticCode: SecStaticCode?
        try #require(SecStaticCodeCreateWithPath(executable as CFURL, [], &staticCode) == errSecSuccess)
        var info: CFDictionary?
        try #require(try SecCodeCopySigningInformation(#require(staticCode), [], &info) == errSecSuccess)
        let dictionary = try #require(info as? [String: Any])
        let identifier = try #require(dictionary[kSecCodeInfoIdentifier as String] as? String)
        let flags = try #require(dictionary[kSecCodeInfoFlags as String] as? UInt32)
        return (identifier, cdhash, SecCodeSignatureFlags(rawValue: flags))
    }

    /// A connected pair of Unix stream sockets: (server side, client side). Both sides time out reads
    /// after a minute so a broken peer fails the test instead of hanging it; `handleClient` sets its own
    /// timeout on the server side. On a busy Mac an answer that needs the main actor can take several
    /// seconds, because other tests run there too.
    private func connectedPair() throws -> (Int32, Int32) {
        var fds: [Int32] = [0, 0]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        var timeout = timeval(tv_sec: 60, tv_usec: 0)
        for fd in fds {
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        }
        return (fds[0], fds[1])
    }
}
