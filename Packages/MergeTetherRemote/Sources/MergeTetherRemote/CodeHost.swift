import Foundation

/// A provider is chosen by setup, never inferred from a remote API response or the executable name.
public enum CodeHost: String, CaseIterable, Identifiable, Codable, Sendable {
    case gitLab, gitHub

    public var id: String { rawValue }
    public var name: String { self == .gitHub ? "GitHub" : "GitLab" }
    public var executable: String { self == .gitHub ? "gh" : "glab" }
    public var numberPrefix: String { self == .gitHub ? "#" : "!" }

    public static func gitHubHostname(_ input: String) -> String? {
        let hostname = input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !hostname.isEmpty, hostname.utf8.count <= 253,
              hostname.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({ label in
                  (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-"
                      && label.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
              }) else { return nil }
        return hostname
    }

    public static func isGitHubRepository(_ path: String) -> Bool {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._")
        return parts.count == 2 && !path.hasSuffix(".git") && parts.allSatisfy {
            !$0.isEmpty && $0 != "." && $0 != ".." && $0.unicodeScalars.allSatisfy(allowed.contains)
        }
    }
}

public extension URL {
    /// GitHub Enterprise can have any hostname. Match only a complete PR path.
    var gitHubPullRequest: (repository: String, number: Int)? {
        guard let parts = URLComponents(url: self, resolvingAgainstBaseURL: false), parts.scheme == "https",
              let host = parts.host, CodeHost.gitHubHostname(host) != nil,
              parts.user == nil, parts.password == nil, parts.port == nil || parts.port == 443,
              !parts.percentEncodedPath.contains("%") else { return nil }
        let path = parts.path.split(separator: "/", omittingEmptySubsequences: false)
        guard path.count == 5, path[0].isEmpty, path[3] == "pull", let number = Int(path[4]),
              number > 0, String(number) == path[4] else { return nil }
        let repo = "\(path[1])/\(path[2])"
        guard CodeHost.isGitHubRepository(repo) else { return nil }
        return (repo, number)
    }

    /// Links pasted from a PR tab are valid input. Evidence and outgoing links still
    /// require the canonical pull request path, without a tab or trailing slash.
    var gitHubPullRequestInput: (repository: String, number: Int)? {
        if let gitHubPullRequest { return gitHubPullRequest }
        guard var parts = URLComponents(url: self, resolvingAgainstBaseURL: false),
              !parts.percentEncodedPath.contains("%") else { return nil }
        var segments = parts.path.components(separatedBy: "/")
        if segments.last == "" { segments.removeLast() }
        if segments.count == 6, let tab = segments.last, ["files", "commits", "checks", "changes"].contains(tab) {
            segments.removeLast()
        }
        parts.path = segments.joined(separator: "/")
        return parts.url?.gitHubPullRequest
    }

    func reviewNoteURL(_ id: Int) -> URL? {
        guard id > 0, var components = URLComponents(url: self, resolvingAgainstBaseURL: false) else { return nil }
        components.query = nil
        if gitHubPullRequest != nil {
            guard let comment = GitHubCommentKind.unpack(id) else { return nil }
            components.fragment = "\(comment.kind.fragment)\(comment.databaseID)"
        } else {
            components.fragment = "note_\(id)"
        }
        return components.url
    }

    var requestProvider: CodeHost { gitHubPullRequest == nil ? .gitLab : .gitHub }
    func requestReference(_ number: Int) -> String { "\(requestProvider.numberPrefix)\(number)" }
}

/// REST and GraphQL each use a separate numeric ID space for these three kinds of comments.
/// Preserve the kind for round trips to the right endpoint and GitHub fragment.
public enum GitHubCommentKind: Int, Sendable, CaseIterable {
    case issue = 1, inline = 2, review = 3

    public var fragment: String {
        switch self {
        case .issue: "issuecomment-"
        case .inline: "discussion_r"
        case .review: "pullrequestreview-"
        }
    }

    public func noteID(_ databaseID: Int) -> Int? {
        guard databaseID > 0, databaseID <= Int.max >> 2 else { return nil }
        return (databaseID << 2) | rawValue
    }

    public static func unpack(_ id: Int) -> (kind: Self, databaseID: Int)? {
        guard id > 3, let kind = Self(rawValue: id & 3) else { return nil }
        return (kind, id >> 2)
    }

    public static func noteID(fragment: String) -> Int? {
        for kind in allCases where fragment.hasPrefix(kind.fragment) {
            return Int(fragment.dropFirst(kind.fragment.count)).flatMap(kind.noteID)
        }
        return nil
    }
}

public extension CodeHost {
    /// Preserve the original card kinds (mr:, todo:, …) and every existing GitLab
    /// card ID. The qualifier is also present on a GitHub-only board.
    func scopedCardID(_ local: String) -> String {
        self == .gitHub ? local + ":gh" : local
    }

    static func service(forCardID id: String) -> CodeHost {
        id.hasSuffix(":gh") ? .gitHub : .gitLab
    }

    static func localCardID(_ id: String) -> String {
        service(forCardID: id) == .gitHub ? String(id.dropLast(3)) : id
    }

    func account(in boardAccount: String) -> String {
        let accounts = boardAccount.components(separatedBy: " | ")
        switch accounts.count {
        case 1: return accounts[0]
        case 2: return accounts[self == .gitLab ? 0 : 1]
        default: return ""
        }
    }
}

public extension RemoteCard {
    var service: CodeHost { .service(forCardID: id) }
    var localID: String { CodeHost.localCardID(id) }
    func viewer(in account: String) -> String? {
        let parts = service.account(in: account).split(separator: "@", maxSplits: 1)
        return parts.count == 2 ? String(parts[0]) : nil
    }
}
