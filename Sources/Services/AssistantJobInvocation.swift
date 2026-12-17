import Foundation

/// Executable MR tasks have full CLI tool access. GitLab action authorization
/// remains in their task instructions and the app's live policy/evidence checks.
/// `pushPermitted` only selects the defense-in-depth Git push guard; it is not OS isolation.
struct AssistantJobInvocation {
    static let buildDirectoryName = "mergetether-build"
    static let pubCacheName = "flutter-pub"
    let workspace: URL
    let evidenceRoot: URL
    var pushPermitted = false

    var helperEvidenceDirectories: [URL] {
        ["verdicts", "ai-assessments", "follow-up-preflight", "follow-up-verifications", "follow-up-locks"]
            .map { evidenceRoot.appending(path: $0, directoryHint: .isDirectory) }
    }

    var schemaURL: URL { workspace.appending(path: "schema.json") }
    var resultURL: URL { workspace.appending(path: "result.json") }
    var temporaryDirectory: URL { workspace.appending(path: "tmp", directoryHint: .isDirectory) }
    func childEnvironment(_ base: [String: String]) -> [String: String] {
        var environment = base
        environment[InstallationStorage.environmentKey] = evidenceRoot.deletingLastPathComponent().path
        for key in ["TMPDIR", "TMP", "TEMP"] { environment[key] = temporaryDirectory.path }
        environment["MERGETETHER_BUILD_DIR"] = temporaryDirectory.appending(path: Self.buildDirectoryName).path
        environment["PUB_CACHE"] = temporaryDirectory.appending(path: Self.pubCacheName).path
        environment["MERGETETHER_RESOURCE_LOG"] = workspace.appending(path: "verification-resources.jsonl").path
        // Java on macOS does not derive java.io.tmpdir from TMPDIR. Quotes are
        // parsed by the JVM itself and preserve Application Support paths.
        let javaTemporaryDirectory = temporaryDirectory.path.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        environment["JAVA_TOOL_OPTIONS"] = [base["JAVA_TOOL_OPTIONS"], "-Djava.io.tmpdir=\"\(javaTemporaryDirectory)\""]
            .compactMap { $0 }.joined(separator: " ")
        return AgentProcessEnvironment.worker(environment, pushPermitted: pushPermitted)
    }
    var claudeTools: String { "default" }
    var claudeSettings: String { #"{"sandbox":{"enabled":false}}"# }

    func codexArguments(model: CodexReviewModel?, thinking: CodexReviewThinking?) -> [String] {
        var arguments = ["exec", "--ignore-user-config", "--ignore-rules", "--ephemeral", "--skip-git-repo-check",
                         "--dangerously-bypass-approvals-and-sandbox",
                         "--disable", "apps", "--disable", "plugins", "--disable", "memories",
                         "--output-schema", schemaURL.path, "--output-last-message", resultURL.path, "--json"]
        if let model { arguments += ["--model", model.rawValue] }
        if let thinking { arguments += ["-c", "model_reasoning_effort=\"\(thinking.rawValue)\""] }
        return arguments + ["-"]
    }

    /// Legacy handoffs without a recorded model keep the model configured in Claude CLI.
    func claudeArguments(model: ClaudeModel?, thinking: CodexReviewThinking?, schema: String = AssistantJobResult.schema) -> [String] {
        var arguments = ["-p", "--dangerously-skip-permissions", "--permission-prompts", "none",
                         "--tools", claudeTools, "--settings", claudeSettings,
                         "--strict-mcp-config", "--mcp-config", #"{"mcpServers":{}}"#,
                         "--no-session-persistence", "--output-format", "json", "--json-schema", schema]
        if let model { arguments += ["--model", model.rawValue] }
        if let thinking { arguments += ["--effort", thinking.rawValue] }
        return arguments
    }

    func prepareEvidenceDirectories() throws {
        for directory in helperEvidenceDirectories + [temporaryDirectory] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                   attributes: [.posixPermissions: 0o700])
        }
    }
}
