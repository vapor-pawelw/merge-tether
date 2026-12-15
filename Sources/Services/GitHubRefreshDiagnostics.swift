import Foundation

/// Session-local diagnostics. The report uses operation labels and recognized
/// error categories, never CLI arguments, response bodies or raw stderr.
@MainActor
final class GitHubRefreshDiagnostics {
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

    func begin(_ label: String, revision: UInt64, now: Date = .now) -> UUID {
        if self.revision != revision {
            self.revision = revision
            active.removeAll()
            failures.removeAll()
        }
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

    static func reason(_ error: any Error) -> String {
        switch error {
        case ProcessRunner.RunError.launchFailed: "Could not start gh"
        case ProcessRunner.RunError.outputCaptureFailed: "Could not read gh output"
        case ProcessRunner.RunError.timedOut, CodeHostError.timedOut: "Timed out"
        case CodeHostError.cliNotInstalled: "GitHub CLI unavailable"
        case CodeHostError.notAuthenticated: "Sign-in or account verification failed"
        case CodeHostError.network: "Network connection failed"
        case CodeHostError.decoding: "Invalid or incomplete GitHub response"
        case CodeHostError.nonZeroExit(let code, let stderr): exitReason(code, stderr: stderr)
        default: "Unexpected error"
        }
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
