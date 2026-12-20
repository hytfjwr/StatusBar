import Foundation
import OSLog
import StatusBarKit

private let logger = Logger(subsystem: "com.statusbar", category: "IPCServer")

// MARK: - Accept Loop

/// Build and start the DispatchSource accept loop.
/// Must be a free function — closures formed inside a @MainActor context
/// inherit MainActor isolation, causing a Swift 6 runtime SIGTRAP when
/// GCD executes them on a background queue.
private func makeAcceptSource(
    fd: Int32,
    dispatcher: CommandDispatcher,
    verifier: IPCPeerVerifier
) -> DispatchSourceRead {
    let source = DispatchSource.makeReadSource(
        fileDescriptor: fd,
        queue: DispatchQueue(label: "com.statusbar.ipc.accept", qos: .utility)
    )
    source.setEventHandler {
        let clientFD = accept(fd, nil, nil)
        guard clientFD >= 0 else {
            logger.debug("IPC accept returned invalid fd")
            return
        }
        logger.debug("IPC accepted client (fd=\(clientFD))")
        handleClient(fd: clientFD, dispatcher: dispatcher, verifier: verifier)
    }
    source.setCancelHandler {
        close(fd)
    }
    source.resume()
    return source
}

/// Handle a single IPC client connection on a detached task. Call right after `accept`.
func handleClient(fd: Int32, dispatcher: CommandDispatcher, verifier: IPCPeerVerifier) {
    // Before anything else: a client can hang up at any point (a rejected one, or sbar exiting during a
    // long plugin install), and a write to it must fail with EPIPE rather than raise SIGPIPE in the app.
    guard disableSIGPIPE(fd: fd) else {
        logger.error("IPC could not set SO_NOSIGPIPE (errno \(errno)); closing the connection")
        close(fd)
        return
    }
    Task.detached {
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        do throws(IPCPeerRejection) {
            try verifier.verify(clientFD: fd)
        } catch {
            rejectClient(fd: fd, rejection: error)
            return
        }

        let request: IPCRequest
        do {
            guard let req = try IPCFraming.readFrame(fd: fd, as: IPCRequest.self) else {
                close(fd)
                logger.warning("IPC client disconnected before sending request")
                return
            }
            request = req
        } catch {
            close(fd)
            logger.error("IPC failed to read request: \(error)")
            return
        }

        logger.debug("IPC received command: \(request.command.handlerKey)")

        // Subscribe commands keep the connection open — hand off to the pump.
        if case let .subscribe(events) = request.command {
            await handleSubscribe(fd: fd, requestID: request.requestID, events: events)
            return
        }

        // Standard request-response path.
        defer { close(fd) }

        // Now that the request is fully read, clear the 5s send timeout so a long-running
        // handler (e.g. pluginsInstall downloading a GitHub release) doesn't accidentally
        // expire SO_SNDTIMEO on the response write if the kernel send buffer is under pressure.
        var noTimeout = timeval(tv_sec: 0, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &noTimeout, socklen_t(MemoryLayout<timeval>.size))

        let response = await dispatcher.dispatch(request)

        do {
            let frame = try IPCFraming.encode(response)
            if !IPCFraming.writeFrame(fd: fd, data: frame) {
                logger.error("IPC failed to write response frame")
            }
        } catch {
            logger.error("IPC failed to encode response: \(error)")
        }
    }
}

/// Makes writes to a peer that has hung up fail with EPIPE instead of raising SIGPIPE.
func disableSIGPIPE(fd: Int32) -> Bool {
    var one: Int32 = 1
    return setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size)) == 0
}

/// Answer a refused client with an error it can print, then close the connection.
/// Nothing is read from it: a refused peer gets no input parsed and cannot hold a worker by sending
/// slowly. The response's request ID is empty; sbar does not match it.
private func rejectClient(fd: Int32, rejection: IPCPeerRejection) {
    defer { close(fd) }
    let pid = ipcPeerPID(fd: fd).map(String.init) ?? "unknown"
    logger.error("IPC rejected client (pid \(pid, privacy: .public)): \(String(describing: rejection), privacy: .public)")

    let response = IPCResponse(requestID: "", result: .failure(.internalError(rejection.clientMessage)))
    guard let frame = try? IPCFraming.encode(response), IPCFraming.writeFrame(fd: fd, data: frame) else {
        logger.debug("IPC failed to send the rejection to the client")
        return
    }
}

/// Handle a subscribe command: send ACK then delegate to the subscriber pump.
/// The pump takes ownership of `fd` and closes it on exit.
private func handleSubscribe(fd: Int32, requestID: String, events: [String]) async {
    // Clear the read timeout — this connection lives until the client disconnects.
    var noTimeout = timeval(tv_sec: 0, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &noTimeout, socklen_t(MemoryLayout<timeval>.size))

    // Prevent SIGPIPE when writing to a disconnected client.
    var one: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

    let ack = IPCResponse(
        requestID: requestID,
        result: .success(.subscribeAck(events: events))
    )
    do {
        let frame = try IPCFraming.encode(ack)
        guard IPCFraming.writeFrame(fd: fd, data: frame) else {
            close(fd)
            logger.error("IPC subscribe: failed to send ACK")
            return
        }
    } catch {
        close(fd)
        logger.error("IPC subscribe: failed to encode ACK: \(error)")
        return
    }

    // The pump owns fd from here — it will close it when done.
    await runSubscriberPump(fd: fd, events: events)
}

// MARK: - IPCServer

/// Unix domain socket server for IPC.
/// Listens on `~/.config/statusbar/statusbar.sock` and dispatches incoming
/// requests to `CommandDispatcher` on the main actor.
@MainActor
final class IPCServer {
    static let shared = IPCServer()

    private var serverFD: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    private let dispatcher = CommandDispatcher()
    private lazy var peerVerifier = IPCPeerVerifier(policy: .current())
    private let socketPath = ipcSocketPath()

    private init() {}

    // MARK: - Lifecycle

    func start() {
        unlink(socketPath)

        serverFD = socket(AF_UNIX, SOCK_STREAM, 0)
        guard serverFD >= 0 else {
            logger.error("Failed to create socket: \(String(cString: strerror(errno)))")
            return
        }

        // bind creates the socket file using the process umask, so there is a
        // TOCTOU window between bind and chmod during which other users can access it.
        // Setting umask to 0o177 (= 0o600 permissions) ensures the socket is created
        // with minimal permissions from the moment bind completes.
        let previousUmask = umask(0o177)
        defer { umask(previousUmask) }

        guard bindSocket() else {
            close(serverFD)
            serverFD = -1
            return
        }

        // Belt and suspenders: redundantly chmod in case the umask is tampered with externally.
        chmod(socketPath, 0o600)

        guard Darwin.listen(serverFD, 5) == 0 else {
            logger.error("Failed to listen: \(String(cString: strerror(errno)))")
            close(serverFD)
            serverFD = -1
            return
        }

        switch peerVerifier.policy {
        case let .requirement(requirement):
            logger.info("IPC clients must satisfy: \(requirement, privacy: .public)")
        case let .rejectAll(reason):
            logger.error("IPC refuses every client: \(reason, privacy: .public)")
        }
        acceptSource = makeAcceptSource(fd: serverFD, dispatcher: dispatcher, verifier: peerVerifier)

        // swiftformat:disable:next redundantSelf
        logger.info("IPC server listening on \(self.socketPath)")
    }

    func stop() {
        acceptSource?.cancel()
        acceptSource = nil
        serverFD = -1
        unlink(socketPath)
        logger.info("IPC server stopped")
    }

    // MARK: - Socket setup

    private func bindSocket() -> Bool {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = socketPath.utf8CString
        guard pathBytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else {
            // swiftformat:disable:next redundantSelf
            logger.error("Socket path too long: \(self.socketPath)")
            return false
        }
        withUnsafeMutablePointer(to: &addr.sun_path) { sunPath in
            pathBytes.withUnsafeBufferPointer { buf in
                guard let base = buf.baseAddress else {
                    return
                }
                _ = memcpy(sunPath, base, buf.count)
            }
        }

        let result = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                bind(serverFD, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else {
            logger.error("Failed to bind socket: \(String(cString: strerror(errno)))")
            return false
        }
        return true
    }
}
