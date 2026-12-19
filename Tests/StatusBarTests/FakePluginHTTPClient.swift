import Foundation
@testable import StatusBar
import Synchronization

/// Answers the installer's GET requests from a table instead of the network. Unknown URLs get 404.
final class FakePluginHTTPClient: PluginHTTPClient {
    struct Reply {
        var status = 200
        var body = Data()
    }

    private let replies = Mutex<[String: Reply]>([:])
    private let fetched = Mutex<[URL]>([])
    private let beforeReply = Mutex<(@Sendable (URL) async -> Void)?>(nil)

    /// URLs requested so far, in order.
    var requests: [URL] {
        fetched.withLock { $0 }
    }

    func set(_ url: String, status: Int = 200, body: Data) {
        replies.withLock { $0[url] = Reply(status: status, body: body) }
    }

    /// Run `action` before answering each request, e.g. to change files while a download is in flight.
    func onFetch(_ action: (@Sendable (URL) async -> Void)?) {
        beforeReply.withLock { $0 = action }
    }

    static func assetURL(owner: String, repo: String, tag: String) -> String {
        "https://github.com/\(owner)/\(repo)/releases/download/\(tag)/p.statusplugin.zip"
    }

    static func releaseJSON(owner: String, repo: String, tag: String, assetURL: String? = nil) -> Data {
        let object: [String: Any] = [
            "tag_name": tag,
            "url": "https://api.github.com/repos/\(owner)/\(repo)/releases/1",
            "assets": [[
                "name": "p.statusplugin.zip",
                "browser_download_url": assetURL ?? Self.assetURL(owner: owner, repo: repo, tag: tag),
            ]],
        ]
        // swiftlint:disable:next force_try
        return try! JSONSerialization.data(withJSONObject: object)
    }

    /// Publish `zip` as release `tag` of `owner/repo`, reachable by tag and, when `latest`, as the
    /// latest release.
    func publish(owner: String, repo: String, tag: String, zip: Data, latest: Bool = true) {
        let release = Self.releaseJSON(owner: owner, repo: repo, tag: tag)
        set("https://api.github.com/repos/\(owner)/\(repo)/releases/tags/\(tag)", body: release)
        if latest {
            set("https://api.github.com/repos/\(owner)/\(repo)/releases/latest", body: release)
        }
        set(Self.assetURL(owner: owner, repo: repo, tag: tag), body: zip)
    }

    func fetch(
        _ request: URLRequest,
        maxBytes: Int,
        allowRedirect: @escaping @Sendable (URL) -> Bool
    ) async throws -> PluginHTTPFetch {
        guard let url = request.url else {
            throw URLError(.badURL)
        }
        fetched.withLock { $0.append(url) }
        if let action = beforeReply.withLock({ $0 }) {
            await action(url)
        }
        let reply = replies.withLock { $0[url.absoluteString] } ?? Reply(status: 404)
        guard reply.body.count <= maxBytes else {
            throw GitHubPluginError.responseTooLarge(limit: maxBytes)
        }
        guard let response = HTTPURLResponse(
            url: url, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: [:]
        ) else {
            throw URLError(.badServerResponse)
        }
        return PluginHTTPFetch(data: reply.body, response: response, rejectedRedirect: nil)
    }
}
