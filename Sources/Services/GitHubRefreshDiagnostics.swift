import Foundation

/// Session-local diagnostics. The report uses operation labels and recognized
/// error categories, never CLI arguments, response bodies or raw stderr.
@MainActor
final class GitHubRefreshDiagnostics {
    enum Catalog: String, CaseIterable {
        case inbox = "PR catalog and details"
        case owned = "Owned PRs"
    }

    private struct CatalogResult {
        let finishedAt: Date
        let failures: [String: Int]
    }

    private struct Operation {
        let label: String
        let startedAt: Date
    }

    private struct Failure {
        let label: String
        let reason: String
        let finishedAt: Date
        let elapsed: Int
    }

    private var revision: UInt64?
    private var active: [UUID: Operation] = [:]
    private var failures: [Failure] = []
    private var catalogs: [Catalog: CatalogResult] = [:]
    private var organizationCheck: String?

    private func useRevision(_ revision: UInt64) {
        if self.revision != revision {
            self.revision = revision
            active.removeAll()
            failures.removeAll()
            catalogs.removeAll()
            organizationCheck = nil
        }
    }

    func begin(_ label: String, revision: UInt64, now: Date = .now) -> UUID {
        useRevision(revision)
        let id = UUID()
        active[id] = .init(label: label, startedAt: now)
        return id
    }

    func finish(_ id: UUID, revision: UInt64, error: (any Error)? = nil, now: Date = .now) {
        guard self.revision == revision, let operation = active.removeValue(forKey: id),
              let error, !(error is CancellationError) else { return }
        let reason = Self.reason(error)
        failures.removeAll { $0.label == operation.label && $0.reason == reason }
        failures.append(.init(label: operation.label, reason: reason, finishedAt: now,
                              elapsed: Self.seconds(since: operation.startedAt, now: now)))
        if failures.count > 16 { failures.removeFirst() }
    }

    func lines(revision: UInt64, now: Date = .now) -> [String] {
        guard self.revision == revision else { return [] }
        let pending = Dictionary(grouping: active.values, by: \.label)
        let running = pending.keys.sorted().compactMap { label -> String? in
            guard let operations = pending[label], let startedAt = operations.map(\.startedAt).min() else { return nil }
            return "In progress: \(label) (\(operations.count) active, oldest \(Self.seconds(since: startedAt, now: now)) s)"
        }
        return running + failures.reversed().map {
            "\($0.finishedAt.ISO8601Format())  \($0.label) — \($0.reason) (\($0.elapsed) s)"
        }
    }

    func recordOrganizationCheck(_ checks: [GitHubProvider.OrganizationAccess], selected: Int,
                                 recheck: Bool, revision: UInt64, now: Date = .now) {
        useRevision(revision)
        var verified = 0
        var failures: [String] = []
        for check in checks {
            switch check {
            case .available: verified += 1
            case .blocked(let reason):
                let flag = reason == .ipAllowList ? "ip_allow_list_failure" : "saml_failure"
                failures.append("GraphQL FORBIDDEN (\(flag)=true)")
            case .unconfirmed(let reason): failures.append("Unconfirmed — \(reason)")
            }
        }
        let action = recheck ? "recheck" : "refresh"
        let summary = "\(action) at \(now.ISO8601Format()), checked=\(checks.count)/\(selected), verified=\(verified)"
        organizationCheck = ([summary] + Set(failures).sorted()).joined(separator: ", ")
    }

    func organizationLine(for service: CodeHostService) -> String {
        var details = [String]()
        if service.githubState.organizationAccessRead != nil { details.append("in progress") }
        if service.accountRevision == revision, let organizationCheck { details.append(organizationCheck) }
        if let block = service.gitHubOrganizationAccessBlock {
            details.append("active block: \(Self.reason(CodeHostError.gitHubOrganizationAccess(block.reason)))")
        }
        if details.isEmpty {
            if service.boardFilter.owners == nil { details.append("not checked for Everything") }
            else if let account = service.boardAccount, service.boardFilter.owners?.subtracting([account.username.lowercased()]).isEmpty == true {
                details.append("no organizations selected")
            } else { details.append("not checked yet") }
        }
        return "Organization access: " + details.joined(separator: " | ")
    }

    func recordCatalog(_ catalog: Catalog, revision: UInt64, failures: [String], now: Date = .now) {
        useRevision(revision)
        let counts = failures.reduce(into: [:]) { $0[$1, default: 0] += 1 }
        catalogs[catalog] = .init(finishedAt: now, failures: counts)
    }

    func catalogLines(revision: UInt64) -> [String] {
        guard self.revision == revision else { return [] }
        return Catalog.allCases.flatMap { catalog -> [String] in
            guard let result = catalogs[catalog] else { return [] }
            let header = "\(catalog.rawValue) at \(result.finishedAt.ISO8601Format())"
            if result.failures.isEmpty { return ["\(header) — No failures"] }
            let sorted = result.failures.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
            var details = sorted.prefix(8).map { "  \($0.key) (\($0.value))" }
            if sorted.count > 8 {
                let omitted = sorted.dropFirst(8).reduce(0) { $0 + $1.value }
                details.append("  Additional failures omitted (\(omitted))")
            }
            return [header] + details
        }
    }

    static func catalogRead<Value: Sendable>(_ label: String, read: @MainActor () async throws -> Value) async
        -> (value: Value?, failure: String?) {
        do { return (try await read(), nil) }
        catch { return (nil, "\(label) — \(reason(error))") }
    }

    static func reason(_ error: any Error) -> String {
        switch error {
        case is CancellationError: "Read cancelled or deferred"
        case let error as DecodingError: decodingReason(error)
        case let error as CocoaError where error.code == .fileReadNoPermission || error.code == .fileReadCorruptFile:
            "Could not read local data"
        case ProcessRunner.RunError.launchFailed: "Could not start gh"
        case ProcessRunner.RunError.outputCaptureFailed: "Could not read gh output"
        case ProcessRunner.RunError.timedOut, CodeHostError.timedOut: "Timed out"
        case CodeHostError.cliNotInstalled: "GitHub CLI unavailable"
        case CodeHostError.notAuthenticated: "Sign-in or account verification failed"
        case CodeHostError.gitHubOrganizationAccess(.sso): "Organization requires SAML SSO authorization"
        case CodeHostError.gitHubOrganizationAccess(.ipAllowList): "Organization IP allow list denied access"
        case CodeHostError.network: "Network connection failed"
        case let mismatch as GitHubProvider.CountMismatch:
            "Incomplete \(mismatch.field.rawValue) after retry (expected=\(mismatch.expected), received=\(mismatch.received), pages=\(mismatch.pages))"
        case let error as GitHubProvider.PendingDraftError: error.rawValue
        case CodeHostError.decoding(let diagnostic):
            GitHubProvider.ReadValidation(rawValue: diagnostic)?.rawValue ?? "Invalid or incomplete GitHub response"
        case CodeHostError.nonZeroExit(let code, let stderr): exitReason(code, stderr: stderr)
        default: "Unexpected error"
        }
    }

    private static let responseFields: Set<String> = [
        "data", "errors", "message", "viewer", "node", "databaseId", "login", "pullRequest", "repository",
        "id", "state", "number", "title", "body", "url", "author", "createdAt", "updatedAt", "avatarUrl", "name",
        "headRefOid", "baseRefOid", "headRefName", "baseRefName", "headRepository", "baseRef", "refUpdateRule",
        "comments", "reviews", "reviewThreads", "latestOpinionatedReviews", "reviewRequests", "timelineItems",
        "nodes", "items", "pageInfo", "hasNextPage", "endCursor", "totalCount", "fullDatabaseId",
        "replyTo", "pullRequestReview", "commit", "commits", "originalCommit", "oid", "submittedAt",
        "isOutdated", "isResolved", "resolvedBy", "viewerCanResolve", "path", "subjectType", "diffSide",
        "line", "originalLine", "startDiffSide", "startLine", "originalStartLine", "previousReviewState", "review", "actor"
    ]

    private static func decodingReason(_ error: DecodingError) -> String {
        let problem: String
        let keys: [any CodingKey]
        switch error {
        case .keyNotFound(let key, let context):
            problem = "Missing field"
            keys = context.codingPath + [key]
        case .valueNotFound(_, let context):
            problem = "Missing value"
            keys = context.codingPath
        case .typeMismatch(_, let context):
            problem = "Unexpected value type"
            keys = context.codingPath
        case .dataCorrupted(let context):
            problem = context.codingPath.isEmpty ? "Malformed response" : "Invalid value"
            keys = context.codingPath
        @unknown default:
            return "Invalid stored or remote data"
        }
        // Never copy decoder debug descriptions or unrecognized keys from dictionaries.
        let path = keys.prefix(16).map { key in
            if key.intValue != nil { return "[]" }
            return responseFields.contains(key.stringValue) ? key.stringValue : "?"
        }.joined(separator: ".").replacingOccurrences(of: ".[]", with: "[]")
        return path.isEmpty ? problem : "\(problem) at \(path)"
    }

    private static func exitReason(_ code: Int32, stderr: String) -> String {
        let status = stderr.range(of: #"(?i)\bHTTP(?:/[0-9.]+)?\s+([45][0-9]{2})\b"#, options: .regularExpression)
        let http = status.map { ", HTTP " + stderr[$0].suffix(3) } ?? ""
        let lower = stderr.lowercased()
        let hint: String
        if lower.contains("rate limit") { hint = ", rate limit" }
        else if lower.contains("insufficient scopes") || lower.contains("required scopes") { hint = ", missing token permissions" }
        else if lower.contains("saml") && lower.contains("sso") { hint = ", SAML SSO authorization required" }
        else if lower.contains("resource not accessible") { hint = ", resource access denied" }
        else if lower.contains("doesn't exist on type") { hint = ", unsupported GraphQL field" }
        else if lower.contains("unknown flag") { hint = ", unsupported gh option" }
        else { hint = "" }
        return "gh exited with code \(code)\(http)\(hint)"
    }

    private static func seconds(since date: Date, now: Date) -> Int {
        Int(max(0, now.timeIntervalSince(date)))
    }
}
