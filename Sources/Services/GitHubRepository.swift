import CryptoKit
import Foundation
import MergeTetherRemote

extension GitHubProvider {
    func repoPath(_ project: Int, _ host: String) async throws -> String {
        let repo = try await repository(project, host)
        return "repos/\(repo.full_name)"
    }

    private static func filePath(_ path: String, ref: String) throws -> String {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~/")
        guard CodeHostService.isFullGitSHA(ref), !path.isEmpty,
              path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
              let encoded = path.addingPercentEncoding(withAllowedCharacters: allowed) else {
            throw CodeHostError.decoding("Invalid GitHub file reference")
        }
        return encoded
    }

    private struct Issue: Decodable {
        struct Link: Decodable { let url: URL }
        let number: Int
        let title: String
        let body: String?
        let state: String
        let html_url: URL
        let pull_request: Link?
    }

    private func mentioned(in request: ChangeRequest, host: String) async throws -> [Issue] {
        let repo = try await repository(request.projectID, host)
        guard request.webURL.gitHubPullRequest?.repository == repo.full_name, request.webURL.host == host else {
            throw CancellationError()
        }
        let text = String(request.title.prefix(300)) + "\n" + String((request.description ?? "").prefix(6_000))
        var seen = Set([request.iid])
        let ids = text.matches(of: /(?:^|[^\w\/#\\-])#([1-9][0-9]*)\b/)
            .compactMap { Int($0.1) }.filter { seen.insert($0).inserted }.prefix(5)
        var references: [Issue] = []
        for number in ids {
            do {
                let item: Issue = try await get("repos/\(repo.full_name)/issues/\(number)", host: host)
                let kind = item.pull_request == nil ? "issues" : "pull"
                guard item.number == number, item.html_url.absoluteString == "https://\(host)/\(repo.full_name)/\(kind)/\(number)"
                else { throw CodeHostError.decoding("GitHub issue identity mismatch") }
                references.append(item)
            } catch let CodeHostError.nonZeroExit(_, diagnostic) where
                CodeHostError.hasHTTPStatus(403, in: diagnostic) || CodeHostError.hasHTTPStatus(404, in: diagnostic) {
                continue
            }
        }
        return references
    }

    private func closing(_ project: Int, _ iid: Int, _ host: String) async throws -> [MRIssueCandidate] {
        struct Related: Decodable, Sendable {
            struct Repo: Decodable, Sendable { let nameWithOwner: String }
            let repository: Repo
            let number: Int
            let title: String
            let body: String
            let url: URL
        }
        struct Response: Decodable { let closingIssuesReferences: Connection<Related> }
        let repo = try await repository(project, host)
        let items: [Related] = try await pages { cursor in
            let page: Response = try await readPull(project, iid, host, fields: """
                closingIssuesReferences(first:100, after:$cursor) {
                  totalCount pageInfo { hasNextPage endCursor }
                  nodes { repository { nameWithOwner } number title body url }
                }
                """, cursor: cursor, paged: true, diagnosticLabel: "PR linked issues")
            return page.closingIssuesReferences
        }
        return try items.map { item in
            let path = item.repository.nameWithOwner
            guard item.number > 0, CodeHost.isGitHubRepository(path),
                  item.url.absoluteString == "https://\(host)/\(path)/issues/\(item.number)" else {
                throw CodeHostError.decoding("Unexpected GitHub issue link")
            }
            let reference = (repo.full_name == path ? "" : path) + "#\(item.number)"
            return .init(issue: .init(reference: reference, title: item.title, url: item.url),
                         relation: .closing, description: item.body)
        }
    }

    func rawDiff(projectID: Int, iid: Int, host: String) async throws -> Data {
        guard iid > 0 else { throw CancellationError() }
        let base = try await repoPath(projectID, host)
        return try await read("\(base)/pulls/\(iid)", host: host, format: .diff)
    }

    func reviewDiffs(projectID: Int, iid: Int, host: String) async throws -> [ReviewDiff] {
        struct Change: Decodable {
            let filename: String
            let previous_filename: String?
            let patch: String?
        }
        let live = try await pull(projectID, iid, host)
        let base = try await repoPath(projectID, host)
        let files: [Change] = try await list("\(base)/pulls/\(iid)/files", host: host)
        guard files.count == live.github?.changedFiles, Set(files.map(\.filename)).count == files.count else {
            throw CodeHostError.decoding("Incomplete GitHub file list")
        }
        return files.map { .init(oldPath: $0.previous_filename ?? $0.filename, newPath: $0.filename, diff: $0.patch ?? "") }
    }

    func diffExcerpt(projectID: Int, iid: Int, host: String) async throws -> [ChangeFileExcerpt] {
        try await reviewDiffs(projectID: projectID, iid: iid, host: host).prefix(10).map {
            .init(newPath: $0.newPath, diff: $0.diff)
        }
    }

    func fetchReviewSourceFile(projectID: Int, path: String, head: String, host: String) async throws -> Data {
        let encoded = try Self.filePath(path, ref: head)
        let base = try await repoPath(projectID, host)
        return try await read("\(base)/contents/\(encoded)?ref=\(head)", host: host, format: .rawFile)
    }

    func fetchFileSHA256(projectID: Int, path: String, ref: String, host: String) async throws -> String {
        struct File: Decodable {
            let type: String
            let path: String
            let encoding: String
            let content: String
            let size: Int
        }
        let encoded = try Self.filePath(path, ref: ref)
        let base = try await repoPath(projectID, host)
        let file: File = try await get("\(base)/contents/\(encoded)?ref=\(ref)", host: host)
        guard file.path == path, file.type == "file", file.encoding == "base64",
              let bytes = Data(base64Encoded: file.content.components(separatedBy: .whitespacesAndNewlines).joined()),
              bytes.count == file.size else { throw CodeHostError.decoding("Unverified GitHub file") }
        return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    func fetchBranchHeadSHA(projectID: Int, branch: String, host: String) async throws -> String {
        struct Branch: Decodable {
            struct Commit: Decodable { let sha: String }
            let name: String
            let commit: Commit
        }
        guard !branch.isEmpty, branch != ".", branch != "..",
              let encoded = branch.addingPercentEncoding(withAllowedCharacters: .alphanumerics) else { throw CancellationError() }
        let base = try await repoPath(projectID, host)
        let response: Branch = try await get("\(base)/branches/\(encoded)", host: host)
        guard response.name == branch, CodeHostService.isFullGitSHA(response.commit.sha) else {
            throw CodeHostError.decoding("Unexpected GitHub branch")
        }
        return response.commit.sha
    }

    func workItem(projectID: Int, number: Int, host: String) async throws -> ReviewWorkItem {
        guard number > 0 else { throw CancellationError() }
        let base = try await repoPath(projectID, host)
        let issue: Issue = try await get("\(base)/issues/\(number)", host: host)
        guard issue.number == number, issue.pull_request == nil else { throw CancellationError() }
        return .init(title: issue.title, description: issue.body, state: issue.state)
    }

    func fetchClosingIssues(projectID: Int, iid: Int, host: String) async throws -> [RemoteMRIssue] {
        try await closing(projectID, iid, host).map(\.issue)
    }

    func fetchIssueCandidates(for request: ChangeRequest, host: String) async throws -> [MRIssueCandidate] {
        let closed = try await closing(request.projectID, request.iid, host)
        let repo = try await repository(request.projectID, host)
        guard request.webURL.gitHubPullRequest?.repository == repo.full_name else { throw CancellationError() }
        var results = closed
        for item in try await mentioned(in: request, host: host) where item.pull_request == nil {
            guard !results.contains(where: { $0.issue.url == item.html_url }) else { continue }
            results.append(.init(issue: .init(reference: "#\(item.number)", title: item.title, url: item.html_url),
                                 relation: .mentioned, description: item.body))
        }
        return results
    }

    func resolveIssueLinks(_ issues: [RemoteMRIssue], for request: ChangeRequest, host: String) async -> [RemoteMRIssue] {
        guard issues.contains(where: { $0.linkURL == nil }),
              let refs = try? await fetchIssueCandidates(for: request, host: host) else { return issues }
        return issues.map { item in
            guard item.linkURL == nil, let match = refs.first(where: { $0.issue.reference == item.reference }) else { return item }
            return .init(reference: item.reference, title: item.title, url: match.issue.linkURL)
        }
    }

    func fetchIssueReferencedMergeRequests(for request: ChangeRequest,
        host: String) async throws -> [ChangeRequest] {
        var related: [ChangeRequest] = []
        for item in try await mentioned(in: request, host: host) where item.pull_request != nil {
            related.append(try await pull(request.projectID, item.number, host))
            if related.count == 2 { break }
        }
        return related
    }
}
