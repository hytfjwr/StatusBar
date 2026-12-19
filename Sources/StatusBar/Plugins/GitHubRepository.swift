import Foundation

// MARK: - GitHubRepository

/// A GitHub repository, parsed and checked once. plugins.yml sources, plugins-lock.yml entries,
/// registry records and the installer all read repositories through this type, so one
/// repository cannot be spelled in a way that one path reads as another repository.
struct GitHubRepository: Hashable {
    let owner: String
    let repo: String

    /// A trailing `.git` on the repository (as in a clone URL) names the same repository and is
    /// dropped, once. A name that still ends in `.git` after that (`weather.git.git`) is refused:
    /// dropping the suffix again in some other path would read it as another repository. So the
    /// `source` and `key` of any accepted repository parse back to the same repository.
    init?(owner: Substring, repo: Substring) {
        let repo = Self.hasGitSuffix(repo) ? repo.dropLast(4) : repo
        guard Self.isValidName(owner), Self.isValidName(repo), !Self.hasGitSuffix(repo)
        else {
            return nil
        }
        self.owner = String(owner)
        self.repo = String(repo)
    }

    /// `github:owner/repo`, as plugins.yml and plugins-lock.yml write a source.
    init?(source: String) {
        guard source.hasPrefix("github:") else {
            return nil
        }
        let parts = source.dropFirst("github:".count).split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2 else {
            return nil
        }
        self.init(owner: parts[0], repo: parts[1])
    }

    /// A GitHub address: `https://github.com/owner/repo` (http too, with or without a trailing
    /// slash or more path such as `/releases/latest`), `github.com/owner/repo`, or `owner/repo`.
    init?(url: String) {
        var path = Substring(url)
        if let components = URLComponents(string: url), components.scheme != nil {
            guard components.host == "github.com" else {
                return nil
            }
            path = Substring(components.path)
        } else if path.hasPrefix("github.com/") {
            path = path.dropFirst("github.com/".count)
        }
        let parts = path.split(separator: "/")
        guard parts.count >= 2 else {
            return nil
        }
        self.init(owner: parts[0], repo: parts[1])
    }

    /// The plugins.yml form, `github:owner/repo`.
    var source: String {
        "github:\(owner)/\(repo)"
    }

    /// The address a registry record keeps, `https://github.com/owner/repo`.
    var url: String {
        "https://github.com/\(owner)/\(repo)"
    }

    /// The form repositories are compared in. GitHub owner and repository names are
    /// case-insensitive, so `github:Alice/Weather` and `github:alice/weather.git` share one key.
    var key: String {
        source.lowercased()
    }

    /// Owner and repository names start alphanumeric and only use `[A-Za-z0-9._-]`, which also
    /// rules out `.` and `..` (path traversal).
    private static func isValidName(_ name: Substring) -> Bool {
        name.wholeMatch(of: /^[a-zA-Z0-9][a-zA-Z0-9._-]*$/) != nil
    }

    private static func hasGitSuffix(_ name: Substring) -> Bool {
        name.lowercased().hasSuffix(".git")
    }
}
