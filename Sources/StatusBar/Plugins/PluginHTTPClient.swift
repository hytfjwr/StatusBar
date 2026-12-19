import Foundation
import Synchronization

// MARK: - PluginHTTPFetch

/// A finished GET. `rejectedRedirect` is set when the request stopped at a redirect that
/// `allowRedirect` refused; `response` is then the 3xx response and `data` is empty.
struct PluginHTTPFetch: Sendable {
    let data: Data
    let response: URLResponse
    let rejectedRedirect: URL?
}

// MARK: - PluginHTTPClient

/// The GET requests the plugin installer makes to GitHub. A protocol so tests can answer
/// without the network.
protocol PluginHTTPClient: Sendable {
    /// Fetch `request`, following only redirects to URLs `allowRedirect` accepts. Throws
    /// `GitHubPluginError.responseTooLarge` as soon as the body is known to exceed `maxBytes`,
    /// so an oversized response is never held in memory.
    func fetch(
        _ request: URLRequest,
        maxBytes: Int,
        allowRedirect: @escaping @Sendable (URL) -> Bool
    ) async throws -> PluginHTTPFetch
}

// MARK: - URLSessionPluginHTTPClient

struct URLSessionPluginHTTPClient: PluginHTTPClient {
    func fetch(
        _ request: URLRequest,
        maxBytes: Int,
        allowRedirect: @escaping @Sendable (URL) -> Bool
    ) async throws -> PluginHTTPFetch {
        let redirectGuard = DownloadRedirectGuard(allow: allowRedirect)
        let (bytes, response) = try await URLSession.shared.bytes(for: request, delegate: redirectGuard)
        if let rejected = redirectGuard.rejectedURL {
            bytes.task.cancel()
            return PluginHTTPFetch(data: Data(), response: response, rejectedRedirect: rejected)
        }
        let data: Data
        do {
            data = try await Self.collect(bytes, expectedLength: response.expectedContentLength, maxBytes: maxBytes)
        } catch {
            // Stop the transfer: leaving the loop does not end it.
            bytes.task.cancel()
            throw error
        }
        return PluginHTTPFetch(data: data, response: response, rejectedRedirect: nil)
    }

    /// Read a body of at most `maxBytes`. A declared length over the limit fails before any byte is
    /// read; a body without one (or with a wrong one) fails at the first byte past the limit.
    static func collect<Bytes: AsyncSequence>(
        _ bytes: Bytes,
        expectedLength: Int64,
        maxBytes: Int
    ) async throws -> Data where Bytes.Element == UInt8 {
        if expectedLength > Int64(maxBytes) {
            throw GitHubPluginError.responseTooLarge(limit: maxBytes)
        }
        var data = Data()
        data.reserveCapacity(expectedLength > 0 ? Int(expectedLength) : 0)
        for try await byte in bytes {
            guard data.count < maxBytes else {
                throw GitHubPluginError.responseTooLarge(limit: maxBytes)
            }
            data.append(byte)
        }
        return data
    }
}

// MARK: - DownloadRedirectGuard

/// Per-request delegate that checks every redirect hop. URLSession follows redirects on its own,
/// so without this only the first URL was checked.
final class DownloadRedirectGuard: NSObject, URLSessionTaskDelegate, Sendable {
    private let allow: @Sendable (URL) -> Bool
    private let rejected = Mutex<URL?>(nil)

    init(allow: @escaping @Sendable (URL) -> Bool = GitHubPluginInstaller.isTrustedDownloadURL) {
        self.allow = allow
    }

    /// The first redirect target that was refused, if any.
    var rejectedURL: URL? {
        rejected.withLock { $0 }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        guard let url = request.url, allow(url) else {
            rejected.withLock { $0 = $0 ?? request.url ?? response.url }
            return nil
        }
        return request
    }
}
