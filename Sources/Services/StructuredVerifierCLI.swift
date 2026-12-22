import Foundation

/// A short, structured read using the selected verifier model. Each caller owns
/// the evidence, decision schema and policy for acting on the response.
enum StructuredVerifierCLI {
    enum Failure: Error { case unavailable, invalidEvidence, invalidOutput }

    struct Configuration: Equatable, Sendable {
        let assistant: AutomationAssistant?
        let model: String
        let effort: String

        init(_ settings: AutomationSettings) {
            assistant = settings.selectedAssistant
            model = settings.verificationModel(for: assistant ?? .codex)
            effort = settings.verificationThinking.rawValue
        }

        init(reviewing settings: AutomationSettings) {
            assistant = settings.selectedAssistant
            model = settings.codingModel(for: assistant ?? .codex)
            effort = settings.codingThinking(for: assistant ?? .codex).rawValue
        }
    }

    private struct Envelope<Response: Decodable>: Decodable {
        let is_error: Bool
        let structured_output: Response?
    }

    @MainActor
    static func run<Response: Decodable>(executable: URL, configuration: Configuration, host: String,
        provider: CodeHost, prompt: String, data: Data, schema: String, usage: AssistantUsageRunner.Context,
        timeout: TimeInterval = 180) async throws -> Response {
        guard let assistant = configuration.assistant else { throw Failure.unavailable }
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let environment = AgentProcessEnvironment.verifier(provider: provider, host: host)
        let thinking = configuration.effort
        let result: Response
        switch assistant {
        case .opencode:
            let response = try await OpenCodeCLI.run(executable: executable, model: configuration.model,
                schema: schema, input: Data((prompt + "\n\n").utf8) + data,
                environment: environment, directory: directory, timeout: timeout, usage: usage)
            guard response.count <= 16_384 else { throw Failure.invalidOutput }
            result = try JSONDecoder().decode(Response.self, from: response)
        case .codex:
            let schemaURL = directory.appending(path: "schema.json")
            let resultURL = directory.appending(path: "result.json")
            try Data(schema.utf8).write(to: schemaURL)
            let arguments = ["exec", "--json", "--ignore-user-config", "--ignore-rules", "--ephemeral",
                "--skip-git-repo-check", "--dangerously-bypass-approvals-and-sandbox", "--model", configuration.model,
                "-c", "model_reasoning_effort=\"\(thinking)\"", "-c", "web_search=\"disabled\"", "-c", "agents.enabled=false",
                "--disable", "apps", "--disable", "plugins", "--disable", "memories",
                "--output-schema", schemaURL.path, "-o", resultURL.path, "-"]
            let output = try await AssistantUsageRunner.run(executable, arguments: arguments, environment: environment,
                currentDirectory: directory, timeout: timeout, input: Data((prompt + "\n\n").utf8) + data, usage: usage)
            guard output.exitCode == 0 else { throw Failure.invalidOutput }
            let response = try Data(contentsOf: resultURL)
            guard response.count <= 16_384 else { throw Failure.invalidOutput }
            result = try JSONDecoder().decode(Response.self, from: response)
        case .claude:
            let arguments = ["-p", prompt, "--model", configuration.model, "--effort", thinking,
                "--dangerously-skip-permissions", "--permission-prompts", "none", "--tools", "default",
                "--settings", #"{"sandbox":{"enabled":false}}"#, "--strict-mcp-config", "--mcp-config", #"{"mcpServers":{}}"#,
                "--setting-sources", "", "--no-session-persistence", "--output-format", "json", "--json-schema", schema]
            let output = try await AssistantUsageRunner.run(executable, arguments: arguments, environment: environment,
                currentDirectory: directory, timeout: timeout, input: data, usage: usage)
            guard output.exitCode == 0, output.stdout.count <= 100_000 else { throw Failure.invalidOutput }
            let envelope = try JSONDecoder().decode(Envelope<Response>.self, from: output.stdout)
            guard !envelope.is_error, let response = envelope.structured_output else { throw Failure.invalidOutput }
            result = response
        }
        try Task.checkCancellation()
        return result
    }
}
